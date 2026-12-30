defmodule FermixCore.Coding.ClaudeTerminalRequestTest do
  @moduledoc """
  A request for approval of a Claude Code session in the owner's terminal, from the
  script's connection to what Claude Code is told, as its own record has it. The
  script and Claude Code are the test: it asks at a real door, writes the record's
  lines, and hands the connection its own ticks, so no clock is waited for.
  """
  # async: false: the points of a request that got no card name no session to pin, and
  # a test reads the whole log for words that must not be in it.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.ClaudeTerminalRequest
  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.History
  alias FermixCore.Coding.Executor.Supervisor, as: Runtime
  alias FermixCore.Coding.Executor.TerminalCards
  alias FermixCore.Coding.Executor.TerminalDoor
  alias FermixCore.Coding.Executor.TerminalRequests
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.TerminalSession
  alias FermixTestSupport.WatchedProcess

  @moduletag :capture_log
  @event [:fermix, :code, :terminal_request]
  # The bound on one exchange with the door, on a busy runner.
  @answer_ms 10_000
  @call "toolu_01Pears0000000000000001"
  @other "toolu_01Pears0000000000000002"
  @input %{"command" => "wc -l pears.txt", "description" => "Count the pears"}
  @ladders %{"file_path" => "/invented/barn/ladders.txt", "limit" => 3}
  @baskets %{"file_path" => "/invented/barn/baskets.txt", "limit" => 3}
  @rows %{"row" => 12}
  @page %{"url" => "https://pears.example/rows", "prompt" => "How many rows are there?"}
  @question %{
    "questions" => [
      %{
        "question" => "Which rows are counted first?",
        "header" => "Rows",
        "options" => [
          %{"label" => "Odd", "description" => "1, 3, 5"},
          %{"label" => "Even", "description" => "2, 4, 6"}
        ],
        "multiSelect" => true
      },
      %{
        "question" => "Which ladder?",
        "header" => "Ladder",
        "options" => [
          %{"label" => "The long one", "description" => "From the barn"},
          %{"label" => "The short one", "description" => "From the shed"}
        ],
        "multiSelect" => false
      }
    ]
  }
  @plan %{
    "plan" => "# Plan: count row 12\n\n1. Read `rows.txt`.\n",
    "planFilePath" => "/invented/plans/count-the-pears.md"
  }
  @allow %{"behavior" => "allow"}
  @deny %{"behavior" => "deny", "message" => "The owner declined."}

  # With `:physical` the session's folder is a real path, as a session's is, and no link.
  setup tags do
    ctx = if tags[:physical], do: physical!(), else: TerminalSession.list!()
    registry = :"claude-terminal-request-#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    clock = :counters.new(1, [])
    now = fn -> :counters.get(clock, 1) end
    holder = {TerminalRequests, name: nil, store: ctx.store, registry: registry, now: now}
    holder = start_supervised!(holder, restart: :temporary)
    TelemetryCapture.attach([@event], agent: "code")
    :ok = TerminalRequests.listen(scope(ctx), registry: registry)

    # A name as short as it can be: the socket's whole path has 103 bytes.
    home = Path.join(System.tmp_dir!(), "td-#{System.unique_integer([:positive, :monotonic])}")
    SafeRm.mark!(home)
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    ctx = Map.merge(ctx, %{holder: holder, scope: scope(ctx), home: home, clock: clock, now: now})
    Map.put(ctx, :door, open(ctx, keeping(tags[:keeps])))
  end

  defp physical! do
    store = CodingStore.start!()
    {:ok, executor} = MachineStore.operation(:executor_id, server: store)
    scope = %{home: "home1", owner: "owner", executor_id: executor, opts: [protected: []]}
    TerminalSession.list!(store: store, scope: scope)
  end

  # What keeps a rule, where the test stands in for it: it tells what it was given, and
  # answers `answer` once the test lets it, or at once.
  defp keeping(nil), do: []
  defp keeping({:at_once, answer}), do: keep_rule(fn -> answer end)
  defp keeping(answer), do: keep_rule(fn -> let(answer) end)

  defp keep_rule(answer) do
    test = self()

    keep = fn store, session, update, match ->
      send(test, {:keep, self(), {store, session, update, match}})
      answer.()
    end

    [keep_rule: keep]
  end

  defp let(answer) do
    receive do
      :kept -> answer
    after
      @answer_ms -> raise "the test let no rule be kept"
    end
  end

  defp scope(ctx),
    do: %{home: "home1", owner: "owner", executor_id: ctx.source.executor_id}

  defp open(ctx, more \\ []) do
    test = self()

    opts = [
      store: ctx.store,
      holder: ctx.holder,
      enabled?: fn -> true end,
      home: Path.dirname(ctx.profile),
      claude_config_dir: ctx.profile,
      hint: fn path -> send(test, {:look_again, path}) && :ok end,
      now: ctx.now,
      # The connection's own message, for the test to hand it.
      schedule: fn message, ms -> send(test, {:scheduled, self(), message, ms}) end
    ]

    source = {ClaudeTerminalRequest, opts ++ more}
    door = {TerminalDoor, name: nil, fermix_home: ctx.home, source: source}
    start_supervised!(door, restart: :temporary)
  end

  # --- the script -------------------------------------------------------------------

  defp ask(ctx, request) when is_map(request), do: ask(ctx, Jason.encode!(request))

  defp ask(ctx, body) do
    address = {:local, TerminalDoor.socket_path(ctx.home)}
    {:ok, socket} = :gen_tcp.connect(address, 0, [:binary, active: false], @answer_ms)
    head = "POST /permission-request HTTP/1.1\r\nhost: localhost\r\n"
    kind = "content-type: application/json\r\ncontent-length: #{byte_size(body)}\r\n\r\n"
    :ok = :gen_tcp.send(socket, [head, kind, body])
    socket
  end

  # It reads the body's own length and goes, as `curl` does: the door may still work.
  defp told(socket) do
    {head, body} = head(socket, "")
    ["HTTP/1.1 " <> <<status::binary-size(3)>> <> _ | lines] = String.split(head, "\r\n")
    "content-length: " <> size = Enum.find(lines, &String.starts_with?(&1, "content-length: "))
    {String.to_integer(status), Jason.decode!(rest(socket, body, String.to_integer(size)))}
  end

  defp head(socket, read) do
    case String.split(read, "\r\n\r\n", parts: 2) do
      [head, body] -> {head, body}
      [_] -> head(socket, read <> more(socket))
    end
  end

  defp rest(_socket, body, size) when byte_size(body) == size, do: body
  defp rest(socket, body, size), do: rest(socket, body <> more(socket), size)

  defp more(socket) do
    {:ok, more} = :gen_tcp.recv(socket, 0, @answer_ms)
    more
  end

  # The door closes a connection once it has done all it had to do for it.
  defp over(socket), do: assert({:error, :closed} = :gen_tcp.recv(socket, 0, @answer_ms))

  defp decision(told), do: %{"hookSpecificOutput" => said(told)}
  defp said(told), do: %{"hookEventName" => "PermissionRequest", "decision" => told}

  # --- the record -------------------------------------------------------------------

  defp request(ctx, input \\ @input), do: TerminalSession.request(ctx, tool(input), input)

  # What Claude Code writes of a call once its question is answered, in the order it was seen
  # to. Nothing of it is there before, not even the message that makes the call: that the
  # call began, then that message with the result. Neither a call that was refused, nor one
  # that only reads, nor a question has a line that it began.
  defp began(ctx, id \\ @call, input \\ @input),
    do: TerminalSession.started(ctx, id, tool(input), input)

  defp result(ctx, how, id \\ @call, input \\ @input),
    do: [call(ctx, id, input), TerminalSession.result(ctx, how, id)]

  defp call(ctx, id \\ @call, input \\ @input),
    do: TerminalSession.call(ctx, id, tool(input), input)

  defp tool(%{"file_path" => _}), do: "Read"
  defp tool(%{"row" => _}), do: "mcp__orchard__read_rows"
  defp tool(%{"url" => _}), do: "WebFetch"
  defp tool(%{"questions" => _}), do: "AskUserQuestion"
  defp tool(%{"plan" => _}), do: "ExitPlanMode"
  defp tool(_input), do: "Bash"

  # The next look of the connection that asked, which reads the record as it is now.
  defp look(ms \\ 100) do
    assert_receive {:scheduled, conn, {:look, _token} = tick, ^ms}
    send(conn, tick)
    conn
  end

  defp looks(n, ms \\ 100), do: for(_ <- 1..n, do: look(ms))

  # The next look of one of several connections, after `ms`.
  defp look_of(conn, ms) do
    assert_receive {:scheduled, ^conn, {:look, _token} = tick, ^ms}
    send(conn, tick)
  end

  # A look that finds nothing, over once the next is asked for: the record can be
  # written on. Gives that next one, for the test to hand over.
  defp look_in_vain(ms \\ 100) do
    conn = look(ms)
    assert_receive {:scheduled, ^conn, {:look, _token} = tick, ^ms}
    fn -> send(conn, tick) end
  end

  # A request that asks what one with a card does, and waits for that card's end. Its next
  # try for a card of its own is the test's to hand over.
  defp behind(ctx, first, more \\ %{}) do
    socket = ask(ctx, Map.merge(request(ctx), more))
    {conn, tick} = tries_again(first)
    %{socket: socket, conn: conn, tick: tick}
  end

  defp tries_again(first) do
    first = first.conn
    assert_receive {:scheduled, conn, {:look, _token} = tick, 100} when conn != first
    {conn, tick}
  end

  # It has its card once the first one's has ended.
  defp has_card(%{conn: conn, tick: tick} = behind) do
    refute_received {:coding_terminal_request, %{state: :open}}
    send(conn, tick)
    assert_receive {:coding_terminal_request, %{state: :open, decision_id: card}}
    Map.put(behind, :card, card)
  end

  # A request with a card. The record has no line of its call, and is not asked for one.
  defp waiting(ctx, input \\ @input, more \\ %{}) do
    socket = ask(ctx, ctx |> request(input) |> Map.merge(more))
    assert_receive {:coding_terminal_request, %{state: :open, decision_id: card}}
    assert_receive {:scheduled, conn, {:limit, _token} = limit, _ms}
    %{socket: socket, conn: conn, card: card, limit: limit}
  end

  # The calls of the session that an app's answer is said to have denied.
  defp denied(ctx) do
    sql = "SELECT denied_call FROM coding_questions WHERE denied_call IS NOT NULL ORDER BY rowid"
    {:ok, rows} = TerminalSession.read(ctx, sql)
    List.flatten(rows)
  end

  defp answer(ctx, card, kind, more \\ %{}) do
    req = Map.merge(req(ctx, card, kind), more)
    Task.async(fn -> TerminalRequests.answer(ctx.holder, ctx.scope, "phone", req) end)
  end

  # Both of one question's options, by their IDs, and a reply of the owner's own words.
  defp answers(ctx) do
    {:ok, %{cards: [%{fields: [rows, ladder]}]}} =
      TerminalRequests.open(ctx.holder, ctx.scope, ctx.task_id)

    both = %{"field_id" => rows.field_id, "value" => Enum.map(rows.options, & &1.id)}
    typed = %{"field_id" => ladder.field_id, "value" => "Neither, use the steps"}
    %{"answers" => [both, typed]}
  end

  defp req(ctx, card, kind) do
    {:ok, %{turn_id: turn, cards: cards}} =
      TerminalRequests.open(ctx.holder, ctx.scope, ctx.task_id)

    shown = Enum.find(cards, &(&1.decision_id == card))

    %{
      "type" => "coding_answer",
      "task_id" => ctx.task_id,
      "turn_id" => turn,
      "decision_id" => card,
      "digest" => shown.digest,
      "choice_id" => Enum.find(shown.choices, &(&1.kind == kind)).id,
      "request_id" => "answer-#{System.unique_integer([:positive])}"
    }
  end

  # How card `id` ended, told once.
  defp ended(id) do
    assert_receive {:coding_terminal_request, %{state: :ended, decision_id: ^id} = told}
    assert_receive {:telemetry, @event, _, %{state: :ended, decision_id: ^id} = point}
    assert Map.take(point, [:outcome, :by]) == Map.take(told, [:outcome, :by])
    {point.outcome, point.by, point.reason}
  end

  # Why the request that was asked got no card, which it was told `waited` ms later.
  defp no_card(waited \\ 0) do
    assert_receive {:telemetry, @event, %{waited_ms: 0}, %{state: :asked, request_id: id}}
    assert_receive {:telemetry, @event, %{waited_ms: ^waited}, %{request_id: ^id} = point}
    assert %{state: :ended} = point
    assert %{outcome: :no_card, vendor: "claude"} = point
    refute is_map_key(point, :decision_id)
    point.reason
  end

  defp questions(ctx) do
    {:ok, [[n]]} = TerminalSession.read(ctx, "SELECT count(*) FROM coding_questions")
    n
  end

  # --- its card ---------------------------------------------------------------------

  # Claude Code writes the message that makes the call only once its question is answered.
  test "a request has its card at once, though the record has no line of its call", ctx do
    before = File.read!(ctx.path)
    %{conn: conn, card: card} = waiting(ctx)
    assert_receive {:scheduled, ^conn, {:look, _token}, 1_000}
    refute_received {:scheduled, _, _, _}
    assert File.read!(ctx.path) == before

    # The session's history has no such step yet, so the card names none.
    {:ok, %{cards: [shown]}} = TerminalRequests.open(ctx.holder, ctx.scope, ctx.task_id)
    assert %{decision_id: ^card, item_id: nil} = shown
  end

  # --- answered ---------------------------------------------------------------------

  test "an app's allow is Claude Code's, and is reported once the call began", ctx do
    %{socket: socket, card: card} = waiting(ctx)

    {:ok, %{cards: [shown]}} = TerminalRequests.open(ctx.holder, ctx.scope, ctx.task_id)
    assert %{kind: "command", detail: detail, task_id: _, turn_id: _} = shown
    assert detail =~ "wc -l pears.txt"

    answer = answer(ctx, card, "allow_once")
    assert told(socket) == {200, decision(@allow)}
    # Claude Code has the answer, and nothing says yet that it took it.
    look_again = look_in_vain()
    refute Task.yield(answer, 0)
    refute_received {:coding_terminal_request, %{state: :ended}}
    TerminalSession.write!(ctx, [began(ctx), result(ctx, :allowed_by_hook)])
    look_again.()
    assert Task.await(answer, @answer_ms) == {:ok, %{accepted: true}}
    assert ended(card) == {:allowed, :app, nil}
    assert denied(ctx) == []

    # One story: every point of it has the request's own ID.
    assert_received {:telemetry, @event, _, %{state: :asked, request_id: id}}
    assert_received {:telemetry, @event, _, %{state: :held, request_id: ^id}}
  end

  test "an app's deny is Claude Code's, and is reported once it says a hook refused", ctx do
    %{socket: socket, card: card} = waiting(ctx)
    answer = answer(ctx, card, "deny")
    assert told(socket) == {200, decision(@deny)}
    # Which call that was is known once the record has it, and not before.
    look_again = look_in_vain()
    assert denied(ctx) == []
    TerminalSession.write!(ctx, result(ctx, :denied_by_hook))
    look_again.()
    assert Task.await(answer, @answer_ms) == {:ok, %{accepted: true}}
    assert ended(card) == {:denied, :app, nil}
    assert denied(ctx) == [@call]
  end

  # Claude Code needs what it asked beside the answers. Its record has no line that says
  # a question began: its result is the first to say that a hook answered it.
  test "a question is answered from an app with all that Claude Code asked", ctx do
    %{socket: socket, card: card} = waiting(ctx, @question)
    answer = answer(ctx, card, "submit", answers(ctx))
    given = %{"Which rows are counted first?" => ["Odd", "Even"]}
    given = Map.put(given, "Which ladder?", "Neither, use the steps")
    told = Map.put(@allow, "updatedInput", Map.put(@question, "answers", given))
    assert told(socket) == {200, decision(told)}
    look_again = look_in_vain()
    refute Task.yield(answer, 0)
    TerminalSession.write!(ctx, result(ctx, :question_by_hook, @call, @question))
    look_again.()
    assert Task.await(answer, @answer_ms) == {:ok, %{accepted: true}}
    assert ended(card) == {:allowed, :app, nil}
  end

  test "a question refused from an app is refused as any call is", ctx do
    %{socket: socket, card: card} = waiting(ctx, @question)
    answer = answer(ctx, card, "deny")
    assert told(socket) == {200, decision(@deny)}
    TerminalSession.write!(ctx, result(ctx, :question_denied, @call, @question))
    look()
    assert Task.await(answer, @answer_ms) == {:ok, %{accepted: true}}
    assert ended(card) == {:denied, :app, nil}
  end

  test "a question that the person answered in the terminal is the terminal's", ctx do
    %{socket: socket, card: card} = waiting(ctx, @question)
    answers = answers(ctx)
    TerminalSession.write!(ctx, result(ctx, :question_in_terminal, @call, @question))
    answer = answer(ctx, card, "submit", answers)
    assert told(socket) == {200, %{}}
    assert Task.await(answer, @answer_ms) == {:error, :already_resolved}
    assert ended(card) == {:allowed, :terminal, nil}
  end

  test "a plan is approved from an app with the plan Claude Code asked about", ctx do
    %{socket: socket, card: card} = waiting(ctx, @plan)
    {:ok, %{cards: [shown]}} = TerminalRequests.open(ctx.holder, ctx.scope, ctx.task_id)
    assert %{kind: "plan", detail: detail, choices: [%{label: "Approve plan"}, _deny]} = shown
    assert detail == @plan["plan"]
    answer = answer(ctx, card, "allow_once")
    assert told(socket) == {200, decision(Map.put(@allow, "updatedInput", @plan))}
    TerminalSession.write!(ctx, began(ctx, @call, @plan))
    look()
    assert Task.await(answer, @answer_ms) == {:ok, %{accepted: true}}
    assert ended(card) == {:allowed, :app, nil}
  end

  test "a plan refused from an app is refused, and Claude Code is told by whom", ctx do
    %{socket: socket, card: card} = waiting(ctx, @plan)
    answer = answer(ctx, card, "deny")
    assert told(socket) == {200, decision(@deny)}
    TerminalSession.write!(ctx, result(ctx, :plan_denied, @call, @plan))
    look()
    assert Task.await(answer, @answer_ms) == {:ok, %{accepted: true}}
    assert ended(card) == {:denied, :app, nil}
  end

  # Of all that Claude Code suggests, it is given back the one rule that was chosen.
  test "a rule chosen in an app goes back to Claude Code as it suggested it", ctx do
    mode = %{"type" => "setMode", "mode" => "acceptEdits", "destination" => "session"}

    for {{kind, destination}, n} <-
          Enum.with_index(%{"allow_session" => "session", "save_rule" => "localSettings"}) do
      input = %{"command" => "wc -l row-#{n}.txt"}
      rules = for to <- ["session", "localSettings"], do: rule(input["command"], to)
      suggested = %{"permission_suggestions" => [mode | rules]}
      %{socket: socket, conn: conn, card: card} = waiting(ctx, input, suggested)
      answer = answer(ctx, card, kind, confirmed(ctx, card, kind))
      chosen = %{"updatedPermissions" => [rule(input["command"], destination)]}
      assert told(socket) == {200, decision(Map.merge(@allow, chosen))}
      TerminalSession.write!(ctx, began(ctx, "toolu_01Pears000000000000003#{n}", input))
      look_of(conn, 100)
      assert Task.await(answer, @answer_ms) == {:ok, %{accepted: true}}
      assert {kind, ended(card)} == {kind, {:allowed, :app, nil}}
    end
  end

  # Claude Code saves the rule as soon as it has the answer, and whoever looks at the
  # folder's settings next has to know it by then. A shell that went elsewhere moves the
  # `cwd` of a request, and not the folder the session is in.
  for {answer, said} <- [{{:ok, 1}, "kept"}, {{:error, :store_unavailable}, "not kept"}] do
    @tag keeps: answer
    test "a rule for good is with the folder's checks before Claude Code has it: #{said}", ctx do
      checkout = Path.dirname(ctx.folder)
      TerminalSession.change!(ctx, "UPDATE coding_tasks SET worktree_root='#{checkout}'")
      rule = rule("wc:*", "localSettings")
      asked = %{"permission_suggestions" => [rule], "cwd" => Path.join(ctx.folder, "rows")}
      %{socket: socket, conn: conn, card: card} = waiting(ctx, @input, asked)
      answer = answer(ctx, card, "save_rule", confirmed(ctx, card, "save_rule"))

      assert_receive {:keep, ^conn, {store, session, ^rule, "Bash(wc:*)"}}
      assert store == ctx.store
      assert %{root: ^checkout, cwd: cwd} = session
      assert cwd == ctx.folder
      # That process answers the script, and it is still in there.
      assert :gen_tcp.recv(socket, 0, 0) == {:error, :timeout}
      send(conn, :kept)

      told = Map.put(@allow, "updatedPermissions", [rule])
      assert told(socket) == {200, decision(told)}
      TerminalSession.write!(ctx, began(ctx))
      look_of(conn, 100)
      assert Task.await(answer, @answer_ms) == {:ok, %{accepted: true}}
      assert ended(card) == {:allowed, :app, nil}
      refute_received {:keep, _conn, _again}
    end
  end

  # The process that answers would have said so, and has ended by then: what it sent the
  # test is there.
  @tag keeps: {:at_once, {:ok, 1}}
  test "no other answer has a rule to keep", ctx do
    rules = [rule("wc:*", "session"), rule("wc:*", "localSettings")]

    for {{input, kind}, n} <-
          Enum.with_index([
            {@input, "allow_once"},
            {@input, "allow_session"},
            {@input, "deny"},
            {@plan, "allow_once"},
            {@question, "submit"}
          ]) do
      suggested = if input == @input, do: %{"permission_suggestions" => rules}, else: %{}
      id = "toolu_01Pears000000000000005#{n}"
      %{socket: socket, conn: conn, card: card} = waiting(ctx, input, suggested)
      down = WatchedProcess.monitor!(conn)
      more = if kind == "submit", do: answers(ctx), else: %{}
      answer = answer(ctx, card, kind, more)
      assert {200, %{"hookSpecificOutput" => %{"decision" => _}}} = told(socket)
      how = if kind == "deny", do: :denied_by_hook, else: :allowed_by_hook
      TerminalSession.write!(ctx, result(ctx, how, id, input))
      look_of(conn, 100)
      assert {kind, Task.await(answer, @answer_ms)} == {kind, {:ok, %{accepted: true}}}
      ended(card)
      assert_receive {:DOWN, ^down, :process, _, _}
    end

    refute_received {:keep, _conn, _given}
  end

  # The owner allowed it a moment ago, so no session there has to have it reviewed. Claude
  # Code saves it at the root of the checkout its session is in.
  @tag :physical
  test "a rule saved from a terminal's card is no change to who works in the checkout", ctx do
    checkout = Path.dirname(ctx.folder)
    TerminalSession.change!(ctx, "UPDATE coding_tasks SET worktree_root='#{checkout}'")
    turn = CodingStore.begin_turn!(ctx.store, "home1", checkout)
    asked = %{"permission_suggestions" => [rule("wc:*", "localSettings")]}
    %{socket: socket, conn: conn, card: card} = waiting(ctx, @input, asked)
    answer = answer(ctx, card, "save_rule", confirmed(ctx, card, "save_rule"))
    assert {200, %{"hookSpecificOutput" => _}} = told(socket)

    settings = Path.join(checkout, ".claude/settings.local.json")
    File.mkdir_p!(Path.dirname(settings))
    File.write!(settings, Jason.encode!(%{permissions: %{allow: ["Bash(wc:*)"]}}))
    {:ok, files} = VendorConfig.project(checkout, checkout)
    assert ConfigReview.holds(ctx.store, checkout, turn.turn_id, files) == {:ok, true}

    TerminalSession.write!(ctx, began(ctx))
    look_of(conn, 100)
    assert Task.await(answer, @answer_ms) == {:ok, %{accepted: true}}
    assert ended(card) == {:allowed, :app, nil}
  end

  defp rule(content, destination) do
    rules = [%{"toolName" => "Bash", "ruleContent" => content}]
    allowed = %{"type" => "addRules", "behavior" => "allow", "destination" => destination}
    Map.put(allowed, "rules", rules)
  end

  # What an answer needs beside its choice: for a rule that is saved, that it was read.
  defp confirmed(ctx, card, "save_rule") do
    req = req(ctx, card, "save_rule")
    {:ok, shown} = TerminalRequests.preview(ctx.holder, ctx.scope, "phone", req)
    %{"confirmation_id" => shown.confirmation_id}
  end

  defp confirmed(_ctx, _card, _kind), do: %{}

  test "what Claude Code suggests in no list is nothing, and the request has its card", ctx do
    for {odd, n} <- Enum.with_index([nil, "Bash(wc:*)", %{"type" => "addRules"}]) do
      input = %{"command" => "wc -l row-#{n}.txt"}
      waiting(ctx, input, %{"permission_suggestions" => odd})
      {:ok, %{cards: cards}} = TerminalRequests.open(ctx.holder, ctx.scope, ctx.task_id)
      assert Enum.map(List.last(cards).choices, & &1.kind) == ~w(allow_once deny)
    end
  end

  # The holder gives the asker only what the card offered, so none is expected.
  test "an answer there are no words for is given to nobody, and said to be so", ctx do
    %{socket: socket, conn: conn, card: card} = waiting(ctx)
    odd = %{kind: :submit, choice: "none", answers: %{"Which pears?" => "All of them"}}

    log =
      capture_log(fn ->
        send(conn, {:terminal_request, card, {:answer, odd}})
        assert told(socket) == {200, %{}}
      end)

    assert log =~ "no words"
    refute log =~ "pears"
    assert ended(card) == {:unanswered, nil, :answer_unusable}
  end

  test "an answer that nothing in the record confirms is not reported as taken", ctx do
    %{socket: socket, card: card} = waiting(ctx)
    answer = answer(ctx, card, "allow_once")
    assert told(socket) == {200, decision(@allow)}
    # Ten seconds of looks, after which the app hears so, and ten minutes of more.
    unconfirmed(ctx, answer, card)
    look_again = look_in_vain(1_000)
    refute_received {:coding_terminal_request, %{state: :ended}}
    look_again.()
    looks(598, 1_000)
    assert ended(card) == {:unanswered, nil, :unconfirmed}
    assert {:ok, %{unconfirmed: []}} = TerminalRequests.open(ctx.holder, ctx.scope, ctx.task_id)
    refute_received {:scheduled, _, {:look, _token}, _}
  end

  # The looks that find nothing of an answer, as the app that gave it is told.
  defp unconfirmed(ctx, answer, card) do
    # The tick from before the answer came is none of the looks after it.
    assert_received {:scheduled, _conn, {:look, _token}, 1_000}
    looks(100)
    assert Task.await(answer, @answer_ms) == {:error, :outcome_unknown}
    assert_receive {:telemetry, @event, _, %{state: :answer_unconfirmed, decision_id: ^card}}
    {:ok, view} = TerminalRequests.open(ctx.holder, ctx.scope, ctx.task_id)
    assert %{cards: [], unconfirmed: [%{decision_id: ^card, actor: "phone"}]} = view
  end

  # As one was seen to run for 14 s: Claude Code had taken the allow, and its record said
  # nothing of the call until its result.
  test "a slow call that only reads ends its card allowed once its result is there", ctx do
    %{socket: socket, card: card} = waiting(ctx, @rows)
    answer = answer(ctx, card, "allow_once")
    assert told(socket) == {200, decision(@allow)}
    unconfirmed(ctx, answer, card)
    look_in_vain(1_000).()
    look_again = look_in_vain(1_000)
    # The message that makes it says nothing of what came of it.
    TerminalSession.write!(ctx, call(ctx, @call, @rows))
    look_again.()
    assert_receive {:scheduled, conn, {:look, _token} = tick, 1_000}
    refute_received {:coding_terminal_request, %{state: :ended}}
    TerminalSession.write!(ctx, TerminalSession.result(ctx, :server_read_by_hook, @call))
    send(conn, tick)
    assert ended(card) == {:allowed, :app, nil}
    refute_received {:telemetry, @event, _, %{state: :answer_refused}}
    refute_received {:scheduled, _, {:look, _token}, _}
  end

  # The record is looked at once more, as it is while anything else is waited for in it.
  test "a door that closes on an answer that nothing confirms reads the record once more", ctx do
    for {line, ending} <- [
          {nil, {:unanswered, nil, :unconfirmed}},
          {:server_read_by_hook, {:allowed, :app, nil}}
        ] do
      input = %{"row" => System.unique_integer([:positive])}
      %{socket: socket, conn: conn, card: card} = waiting(ctx, input)
      answer = answer(ctx, card, "allow_once")
      assert told(socket) == {200, decision(@allow)}
      unconfirmed(ctx, answer, card)
      gone = WatchedProcess.monitor!(conn)
      TerminalSession.write!(ctx, if(line, do: result(ctx, line, @call, input), else: ""))
      :ok = stop_supervised(TerminalDoor)
      assert_receive {:DOWN, ^gone, :process, _, _}
      assert ended(card) == ending
      open(ctx)
    end
  end

  test "a holder that goes leaves an answer that nothing confirms to the next one", ctx do
    %{socket: socket, conn: conn, card: card} = waiting(ctx, @rows)
    answer = answer(ctx, card, "allow_once")
    assert told(socket) == {200, decision(@allow)}
    unconfirmed(ctx, answer, card)
    gone = WatchedProcess.monitor!(conn)
    Process.exit(ctx.holder, :kill)
    assert_receive {:DOWN, ^gone, :process, _, _}
    refute_received {:telemetry, @event, _, %{state: :ended, decision_id: ^card}}
    sql = "SELECT state FROM coding_questions"
    assert TerminalSession.read(ctx, sql) == {:ok, [["answering"]]}
  end

  test "a card is settled by the first line that says something of its call", ctx do
    %{socket: socket, card: card} = waiting(ctx)
    queued = %{"promptId" => "next", "turnPromptId" => "next", "promptSource" => "queued"}
    TerminalSession.write!(ctx, TerminalSession.prompt(ctx, "p", "And the plums", queued))
    look_again = look_in_vain(1_000)
    refute_received {:coding_terminal_request, %{state: :ended}}
    TerminalSession.write!(ctx, began(ctx))
    look_again.()
    assert told(socket) == {200, %{}}
    assert ended(card) == {:allowed, :terminal, nil}
  end

  @by_app {:allowed, :app, nil}
  @allowed {:allowed, :terminal, nil}
  @denied {:denied, :terminal, nil}
  @over {:unanswered, nil, :call_over}

  # What the record says of the call, and how its card ends where Claude Code was told an
  # app's allow, an app's deny, and nothing.
  for {line, allow, deny, nothing} <- [
        {:started, @by_app, @allowed, @allowed},
        {:allowed_by_hook, @by_app, @allowed, @allowed},
        {:read_by_hook, @by_app, @allowed, @allowed},
        {:allowed_in_terminal, @allowed, @allowed, @allowed},
        {:allowed_by_rule, @allowed, @allowed, @allowed},
        {:allowed_by_orchard, @allowed, @allowed, @allowed},
        {:denied_by_hook, @denied, {:denied, :app, nil}, @denied},
        {:declined, @denied, @denied, @denied},
        {:declined_before, @denied, @denied, @denied},
        {:stopped_before_run, @denied, @denied, @denied},
        {:stopped_during_run, @by_app, @allowed, @allowed},
        {:accepted_and_stopped_before_run, @denied, @denied, @denied},
        {:accepted_and_stopped_during_run, @by_app, @allowed, @allowed},
        {:accepted_and_declined, @denied, @denied, @denied},
        {:refused_by_rule, @denied, @denied, @denied},
        {:only_before_run, @over, @over, @over}
      ] do
    @endings %{"allow_once" => allow, "deny" => deny, nil => nothing}
    test "how a card ends by what the record says of its call: #{line}", ctx do
      for {{told, ending}, n} <- Enum.with_index(@endings) do
        id = "toolu_01Pears000000000000001#{n}"
        input = %{"command" => "wc -l row-#{n}.txt"}
        waiting = waiting(ctx, input)
        said = said_lines(ctx, unquote(line), id, input)
        assert {told, over(ctx, waiting, told, said)} == {told, ending}
      end
    end
  end

  # Ends the card that waits: Claude Code is told `kind`, or nothing, and then the record
  # has `lines`.
  defp over(ctx, %{socket: socket, conn: conn, card: card}, nil, lines) do
    TerminalSession.write!(ctx, lines)
    look_of(conn, 1_000)
    assert told(socket) == {200, %{}}
    ended(card)
  end

  defp over(ctx, %{socket: socket, conn: conn, card: card}, kind, lines) do
    answer = answer(ctx, card, kind)
    assert told(socket) == {200, decision(if(kind == "deny", do: @deny, else: @allow))}
    TerminalSession.write!(ctx, lines)
    look_of(conn, 100)
    ending = {_outcome, by, _reason} = ended(card)

    # The app that answered hears whose answer counted, or that nobody knows.
    heard = %{
      app: {:ok, %{accepted: true}},
      terminal: {:error, :already_resolved},
      nil: {:error, :outcome_unknown}
    }

    assert Task.await(answer, @answer_ms) == heard[by]
    ending
  end

  defp said_lines(ctx, :started, id, input), do: began(ctx, id, input)

  defp said_lines(ctx, line, id, input), do: [call(ctx, id, input), said_line(ctx, line, id)]

  # Two deciders that Claude Code can name one day, or names already.
  defp said_line(ctx, :allowed_by_orchard, id) do
    decided = %{"decision" => "accept", "source" => "orchard"}
    TerminalSession.result(ctx, :allowed_by_hook, id, %{"permissionDecision" => decided})
  end

  defp said_line(ctx, :refused_by_rule, id) do
    decided = %{"decision" => "reject", "source" => "config", "reasonType" => "rule"}
    TerminalSession.result(ctx, :denied_by_hook, id, %{"permissionDecision" => decided})
  end

  # Marks that were not seen on one line.
  defp said_line(ctx, :accepted_and_stopped_before_run, id),
    do: accepted(ctx, id, %{"toolCallEnded" => "stopped_before_run"})

  defp said_line(ctx, :accepted_and_stopped_during_run, id),
    do: accepted(ctx, id, %{"toolCallEnded" => "stopped_during_run"})

  defp said_line(ctx, :accepted_and_declined, id),
    do: accepted(ctx, id, %{"toolDenialByPerson" => true})

  defp said_line(ctx, how, id), do: TerminalSession.result(ctx, how, id)

  defp accepted(ctx, id, marks), do: TerminalSession.result(ctx, :allowed_by_hook, id, marks)

  # Claude Code asks at once for the reads of one message, writes both calls after both
  # requests, and takes an answer to one while the other waits. Its record has no line
  # that says a read began.
  test "of two calls that wait at once each is answered and settled on its own", ctx do
    [first, second] = for input <- [@ladders, @baskets], do: waiting(ctx, input)
    TerminalSession.write!(ctx, [call(ctx, @call, @ladders), call(ctx, @other, @baskets)])
    answer = answer(ctx, second.card, "allow_once")
    assert told(second.socket) == {200, decision(@allow)}
    TerminalSession.write!(ctx, TerminalSession.result(ctx, :read_by_hook, @other))
    # What the record says of the second is nothing of the first.
    look_of(first.conn, 1_000)
    look_of(second.conn, 100)
    assert Task.await(answer, @answer_ms) == {:ok, %{accepted: true}}
    assert ended(second.card) == {:allowed, :app, nil}

    {:ok, %{cards: [shown]}} = TerminalRequests.open(ctx.holder, ctx.scope, ctx.task_id)
    assert shown.decision_id == first.card
    answer = answer(ctx, first.card, "deny")
    assert told(first.socket) == {200, decision(@deny)}
    TerminalSession.write!(ctx, TerminalSession.result(ctx, :denied_by_hook, @call))
    look_of(first.conn, 100)
    assert Task.await(answer, @answer_ms) == {:ok, %{accepted: true}}
    assert ended(first.card) == {:denied, :app, nil}
  end

  # What Claude Code was seen to write once the person answered at the terminal: the
  # command they allowed began first; of the No, or Esc, the line that settles it came
  # before the message that makes the call; a session that was stopped has only these two.
  for {said, lines, ending} <- [
        {"yes", [:began, :call, :allowed_in_terminal], @allowed},
        {"no", [:declined_call, :call, :declined], @denied},
        {"stop", [:call, :stopped_before_run], @denied}
      ],
      script <- ["gone", "still there"] do
    test "a #{said} in the terminal ends the card, with the script #{script}", ctx do
      %{socket: socket, conn: conn, card: card} = waiting(ctx)
      if unquote(script) == "gone", do: :ok = :gen_tcp.close(socket)
      ms = if unquote(script) == "gone", do: 100, else: 1_000
      assert_receive {:scheduled, ^conn, {:look, _token} = tick, ^ms}
      TerminalSession.write!(ctx, for(line <- unquote(lines), do: line_of(ctx, line)))
      send(conn, tick)
      assert ended(card) == unquote(Macro.escape(ending))
      if unquote(script) == "still there", do: assert(told(socket) == {200, %{}})
      assert denied(ctx) == []
    end
  end

  defp line_of(ctx, :began), do: began(ctx)
  defp line_of(ctx, :call), do: call(ctx)
  defp line_of(ctx, :declined_call), do: TerminalSession.declined(ctx, @call, "Bash", @input)
  defp line_of(ctx, how), do: TerminalSession.result(ctx, how, @call)

  test "a result that is there before the message that makes its call counts too", ctx do
    %{card: card} = waiting(ctx)
    TerminalSession.write!(ctx, TerminalSession.result(ctx, :declined, @call))
    look_again = look_in_vain(1_000)
    refute_received {:coding_terminal_request, %{state: :ended}}
    TerminalSession.write!(ctx, call(ctx))
    look_again.()
    assert ended(card) == {:denied, :terminal, nil}
  end

  # --- two calls of one message -----------------------------------------------------

  # Of two commands in one message Claude Code asks for the second once the first is
  # answered. While the first waits the record has a line of neither, and the result of the
  # first can come after the second was asked for.
  for {inputs, plums} <- [
        {"different", %{"command" => "wc -l plums.txt"}},
        {"equal", @input}
      ],
      {there, before, later} <- [
        {"all its lines", [:began, :calls, :result], []},
        {"its result yet to come", [:began, :calls], [:result]},
        {"only that it began", [:began], [:calls, :result]}
      ] do
    test "the second of two commands with #{inputs} inputs is its own, with #{there}", ctx do
      plums = unquote(Macro.escape(plums))

      lines = %{
        began: began(ctx),
        calls: [call(ctx), call(ctx, @other, plums)],
        result: TerminalSession.result(ctx, :allowed_by_hook, @call)
      }

      %{socket: socket, card: card} = waiting(ctx)
      answer = answer(ctx, card, "allow_once")
      assert told(socket) == {200, decision(@allow)}
      TerminalSession.write!(ctx, Enum.map(unquote(before), &lines[&1]))
      look()
      assert Task.await(answer, @answer_ms) == {:ok, %{accepted: true}}
      assert ended(card) == {:allowed, :app, nil}

      %{socket: socket, conn: conn, card: card} = waiting(ctx, plums)
      TerminalSession.write!(ctx, Enum.map(unquote(later), &lines[&1]))
      assert_receive {:scheduled, ^conn, {:look, _token} = tick, 1_000}
      send(conn, tick)
      assert_receive {:scheduled, ^conn, {:look, _token}, 1_000}
      refute_received {:coding_terminal_request, %{state: :ended}}

      # And what the record says of the second is this card's.
      answer = answer(ctx, card, "deny")
      assert told(socket) == {200, decision(@deny)}
      TerminalSession.write!(ctx, TerminalSession.result(ctx, :denied_by_hook, @other))
      look_of(conn, 100)
      assert Task.await(answer, @answer_ms) == {:ok, %{accepted: true}}
      assert ended(card) == {:denied, :app, nil}
      assert denied(ctx) == [@other]
    end
  end

  # The second can come before the record has a word on the first, whose card then stands.
  # What an app's no comes to is written a fifth of a second after it.
  test "an equal request waits for the first one's end, and is not settled by its lines", ctx do
    first = waiting(ctx)
    answer = answer(ctx, first.card, "deny")
    assert told(first.socket) == {200, decision(@deny)}
    %{conn: conn, tick: tick} = second = behind(ctx, first)
    send(conn, tick)
    {^conn, tick} = tries_again(first)

    TerminalSession.write!(ctx, result(ctx, :denied_by_hook))
    look_of(first.conn, 100)
    assert Task.await(answer, @answer_ms) == {:ok, %{accepted: true}}
    assert ended(first.card) == {:denied, :app, nil}
    second = has_card(%{second | tick: tick})
    look_of(conn, 1_000)
    assert_receive {:scheduled, ^conn, {:look, _token}, 1_000}
    refute_received {:coding_terminal_request, %{state: :ended}}
    assert denied(ctx) == [@call]

    answer = answer(ctx, second.card, "allow_once")
    assert told(second.socket) == {200, decision(@allow)}
    TerminalSession.write!(ctx, [began(ctx, @other), result(ctx, :allowed_by_hook, @other)])
    look_of(conn, 100)
    assert Task.await(answer, @answer_ms) == {:ok, %{accepted: true}}
    assert ended(second.card) == {:allowed, :app, nil}
    assert denied(ctx) == [@call]
  end

  # Of a call that was let run only that it began is there by then.
  test "nor by the lines of one that was allowed, which come after its card is made", ctx do
    first = waiting(ctx)
    answer = answer(ctx, first.card, "allow_once")
    assert told(first.socket) == {200, decision(@allow)}
    second = behind(ctx, first)
    TerminalSession.write!(ctx, began(ctx))
    look_of(first.conn, 100)
    assert Task.await(answer, @answer_ms) == {:ok, %{accepted: true}}
    assert ended(first.card) == {:allowed, :app, nil}

    %{conn: conn} = second = has_card(second)
    made = [call(ctx), call(ctx, @other)]
    TerminalSession.write!(ctx, [made, TerminalSession.result(ctx, :allowed_by_hook, @call)])
    look_of(conn, 1_000)
    assert_receive {:scheduled, ^conn, {:look, _token}, 1_000}
    refute_received {:coding_terminal_request, %{state: :ended}}
    answer = answer(ctx, second.card, "deny")
    assert told(second.socket) == {200, decision(@deny)}
    TerminalSession.write!(ctx, TerminalSession.result(ctx, :denied_by_hook, @other))
    look_of(conn, 100)
    assert Task.await(answer, @answer_ms) == {:ok, %{accepted: true}}
    assert ended(second.card) == {:denied, :app, nil}
    assert denied(ctx) == [@other]
  end

  # Two calls ask the same by the time the holder takes it, or the record is gone.
  for {how, reason} <- [{"names two calls", :several_calls}, {"is gone", :record_unreadable}] do
    test "a card ends at once where the record, looked at once it is made, #{how}", ctx do
      first = waiting(ctx)
      second = behind(ctx, first)
      twins = [began(ctx), for(n <- 6..7, do: call(ctx, "toolu_01Pears000000000000000#{n}"))]
      TerminalSession.write!(ctx, twins)
      look_of(first.conn, 1_000)
      assert ended(first.card) == {:allowed, :terminal, nil}
      if unquote(reason) == :record_unreadable, do: SafeRm.rm!(ctx.path)
      %{card: card, conn: conn, socket: socket} = has_card(second)
      assert ended(card) == {:unanswered, nil, unquote(reason)}
      assert told(socket) == {200, %{}}
      refute_received {:scheduled, ^conn, _, _}
    end
  end

  test "an app that answers after the terminal did gives Claude Code nothing", ctx do
    %{socket: socket, card: card} = waiting(ctx)
    TerminalSession.write!(ctx, began(ctx))
    answer = answer(ctx, card, "deny")
    assert told(socket) == {200, %{}}
    assert Task.await(answer, @answer_ms) == {:error, :already_resolved}
    assert ended(card) == {:allowed, :terminal, nil}
    assert denied(ctx) == []
  end

  # The app's answer was given, and the person's came first all the same.
  test "a No in the terminal that beat an app's allow is the terminal's", ctx do
    %{socket: socket, card: card} = waiting(ctx)
    answer = answer(ctx, card, "allow_once")
    assert told(socket) == {200, decision(@allow)}
    TerminalSession.write!(ctx, result(ctx, :declined))
    look()
    assert Task.await(answer, @answer_ms) == {:error, :already_resolved}
    assert ended(card) == {:denied, :terminal, nil}
  end

  # What an app can show of a tool that Fermix has no words of its own for, and of a page:
  # an app offers no allow for a card that says nothing.
  test "a connected server's tool and a page to fetch have cards that say what is asked", ctx do
    shown =
      for input <- [@rows, @page] do
        %{card: card} = waiting(ctx, input)
        {:ok, %{cards: cards}} = TerminalRequests.open(ctx.holder, ctx.scope, ctx.task_id)
        Enum.find(cards, &(&1.decision_id == card))
      end

    # A rule that names no more than the server's tool is none that Fermix offers.
    [server, page] = shown
    assert {server.kind, page.kind} == {"tool", "tool"}
    assert Enum.map(server.choices, & &1.kind) == ["allow_once", "deny"]
    assert Enum.map(page.choices, & &1.kind) == ["allow_once", "save_rule", "deny"]
    assert server.title == "mcp__orchard__read_rows"

    assert Jason.decode!(server.detail) ==
             %{"tool" => server.title, "input" => @rows, "reason" => nil, "rules" => []}

    assert page.title == "Fetch pears.example"
    assert page.detail == @page["url"] <> "\n\n" <> @page["prompt"]
  end

  # --- the caller goes --------------------------------------------------------------

  test "a script that Claude Code ended is asked no more, and the record says why", ctx do
    %{socket: socket, conn: conn, card: card} = waiting(ctx)
    gone = WatchedProcess.monitor!(conn)
    :ok = :gen_tcp.close(socket)
    assert_receive {:scheduled, ^conn, {:look, _token} = tick, 100}
    # No app can answer it now, though it is in the session's list until its ending.
    %{holder: holder, scope: scope, task_id: task} = ctx
    assert {:error, :already_resolved} = TerminalRequests.question(holder, scope, task, card)
    assert {:ok, %{cards: [%{decision_id: ^card}]}} = TerminalRequests.open(holder, scope, task)
    TerminalSession.write!(ctx, began(ctx))
    send(conn, tick)
    assert ended(card) == {:allowed, :terminal, nil}
    assert_receive {:DOWN, ^gone, :process, _, _}
  end

  # The person answered as the owner did: Claude Code had ended the script already.
  test "an app's answer that the script was not there to take is not said to be it", ctx do
    %{socket: socket, conn: conn, card: card} = waiting(ctx)
    true = :erlang.suspend_process(conn)
    answer = answer(ctx, card, "allow_once")
    assert_receive {:coding_terminal_request, %{state: :answered, decision_id: ^card}}
    :ok = :gen_tcp.close(socket)
    true = :erlang.resume_process(conn)
    assert_receive {:scheduled, ^conn, {:look, _token} = tick, 100}
    TerminalSession.write!(ctx, began(ctx))
    send(conn, tick)
    assert ended(card) == {:allowed, :terminal, nil}
    assert Task.await(answer, @answer_ms) == {:error, :already_resolved}
  end

  test "a script that went for no reason in the record leaves its card unanswered", ctx do
    %{socket: socket, card: card} = waiting(ctx)
    # Its tick from before the hang-up is no look of the ones after it.
    assert_receive {:scheduled, conn, {:look, _token} = stale, 1_000}
    :ok = :gen_tcp.close(socket)
    assert_receive {:scheduled, ^conn, {:look, _token} = first, 100}
    send(conn, stale)
    send(conn, first)
    looks(19)
    assert ended(card) == {:unanswered, nil, :hung_up}
    refute_received {:scheduled, _, _, 100}
  end

  # The connection hears of it once it has the card.
  test "one that goes while its card is made leaves one that ends", ctx do
    :ok = :sys.suspend(ctx.holder)
    socket = ask(ctx, request(ctx))
    assert_receive {:telemetry, @event, _, %{state: :asked}}
    :ok = :gen_tcp.close(socket)
    :ok = :sys.resume(ctx.holder)
    assert_receive {:coding_terminal_request, %{state: :open, decision_id: card}}
    looks(20)
    assert ended(card) == {:unanswered, nil, :hung_up}
  end

  test "a request is given up a minute before Claude Code ends its script", ctx do
    socket = ask(ctx, request(ctx))
    assert_receive {:scheduled, conn, {:limit, _token} = limit, ms}
    assert ms == 12 * 60 * 60 * 1_000 - 60_000
    assert_receive {:coding_terminal_request, %{state: :open, decision_id: card}}
    send(conn, limit)
    assert told(socket) == {200, %{}}
    assert ended(card) == {:unanswered, nil, :limit}
  end

  # --- what goes under it -----------------------------------------------------------

  test "without its holder a session that waits is given no answer at all", ctx do
    %{socket: socket, card: card} = waiting(ctx)
    down = WatchedProcess.monitor!(ctx.holder)
    Process.exit(ctx.holder, :kill)
    assert_receive {:DOWN, ^down, :process, _, _}
    assert {503, %{"error" => _}} = told(socket)
    refute_received {:telemetry, @event, _, %{state: :ended, decision_id: ^card}}

    # Nor is one that asks while there is none, which is held by nobody.
    socket = ask(ctx, request(ctx, %{"command" => "wc -l plums.txt"}))
    assert {503, _} = told(socket)
    assert_received {:telemetry, @event, _, %{state: :asked}}
    assert no_card() == :holder_unavailable
  end

  # Such an answer has no request to be a point of, and says why all the same.
  test "an answer to a card that nobody holds is a point that says why", ctx do
    %{socket: socket, card: card} = waiting(ctx)
    late = %{"task_id" => ctx.task_id, "turn_id" => "t", "digest" => "d", "choice_id" => "c"}
    late = Map.merge(late, %{"decision_id" => card, "request_id" => "a"})
    answered = &TerminalRequests.answer(ctx.holder, ctx.scope, "phone", Map.merge(late, &1))
    assert answered.(%{"decision_id" => "no-card"}) == {:error, :inactive}
    assert unheld() == :inactive

    TerminalSession.write!(ctx, began(ctx))
    look(1_000)
    assert told(socket) == {200, %{}}
    assert ended(card) == {:allowed, :terminal, nil}
    assert answered.(%{}) == {:error, :already_resolved}
    assert unheld() == :already_resolved

    # The holder goes while an answer is on its way, and then there is none.
    %{socket: socket, card: card} = waiting(ctx, %{"command" => "wc -l plums.txt"})
    answer = answer(ctx, card, "allow_once")
    assert told(socket) == {200, decision(@allow)}
    down = WatchedProcess.monitor!(ctx.holder)
    Process.exit(ctx.holder, :kill)
    assert_receive {:DOWN, ^down, :process, _, _}
    assert Task.await(answer, @answer_ms) == {:error, :outcome_unknown}
    assert unheld() == :outcome_unknown
    assert answered.(%{}) == {:error, :inactive}
    assert unheld() == :inactive
  end

  defp unheld(state \\ :answer_refused) do
    assert_receive {:telemetry, @event, _, %{state: ^state, request_id: nil} = point}
    refute is_map_key(point, :decision_id)
    point.reason
  end

  # A point has one word for every fault of the store's.
  test "an answer that the store could not take is refused, and the log says why", ctx do
    %{card: card} = waiting(ctx)
    req = req(ctx, card, "allow_once")
    answer = &TerminalRequests.answer(ctx.holder, ctx.scope, "phone", Map.merge(req, &1))
    TerminalSession.change!(ctx, "ALTER TABLE coding_questions RENAME TO away")

    # To a card that is held, and to one that nobody holds.
    for more <- [%{}, %{"decision_id" => "no-card"}] do
      log = capture_log(fn -> assert {:error, _why} = answer.(more) end)
      assert log =~ ~r/answer to a request for approval was not taken: .*coding_questions/
      refute log =~ "pears"
    end

    assert_receive {:telemetry, @event, _, %{state: :answer_refused, decision_id: ^card} = point}
    assert point.reason == :operation_failed
    assert unheld() == :operation_failed

    # What an app got wrong has a word of its own, which the point has.
    TerminalSession.change!(ctx, "ALTER TABLE away RENAME TO coding_questions")
    log = capture_log(fn -> assert answer.(%{"digest" => "no"}) == {:error, :changed_action} end)
    refute log =~ "not taken"
  end

  test "a preview of a card that nobody holds is a point too, and the log has a fault", ctx do
    asked = %{"task_id" => ctx.task_id, "turn_id" => "t", "decision_id" => "no-card"}
    asked = Map.merge(asked, %{"digest" => "d", "choice_id" => "c"})
    preview = fn -> TerminalRequests.preview(ctx.holder, ctx.scope, "phone", asked) end
    assert preview.() == {:error, :inactive}
    assert unheld(:preview_refused) == :inactive

    TerminalSession.change!(ctx, "ALTER TABLE coding_questions RENAME TO away")
    log = capture_log(fn -> assert {:error, _why} = preview.() end)
    assert log =~ ~r/not shown the rule of a request for approval: .*coding_questions/
    assert unheld(:preview_refused) == :operation_failed
  end

  test "a door that closes gives a session that waits no answer at all", ctx do
    waiting = for row <- 1..2, do: waiting(ctx, %{"command" => "wc -l row-#{row}.txt"})
    :ok = stop_supervised(TerminalDoor)
    for %{socket: socket} <- waiting, do: assert({503, %{"error" => _}} = told(socket))
    for %{card: card} <- waiting, do: assert(ended(card) == {:unanswered, nil, :door_closed})
  end

  # The runtime a daemon has, which holds the holder beside the switch: with no session
  # it was started on, so nothing in it asks a coding CLI.
  test "in the coding runtime a holder that dies takes nothing with it", ctx do
    children = runtime(ctx)
    kept = Map.take(ctx, [:home, :now])
    ctx = Map.merge(TerminalSession.list!(store: MachineStore), kept)
    ctx = Map.merge(ctx, %{holder: TerminalRequests, scope: scope(ctx)})
    :ok = TerminalRequests.listen(ctx.scope)
    :ok = stop_supervised(TerminalDoor)
    open(ctx)

    %{socket: socket, card: card} = waiting(ctx)
    holder = Process.whereis(TerminalRequests)
    Process.exit(holder, :kill)
    assert {503, _} = told(socket)
    # The next one ends the card, and holds what is asked from here on.
    assert ended(card) == {:unanswered, nil, :lost}
    assert Process.whereis(TerminalRequests) not in [nil, holder]
    %{socket: socket, card: card} = waiting(ctx, %{"command" => "wc -l plums.txt"})
    assert Supervisor.which_children(Runtime) == children

    # Four in a minute, which would end the runtime itself were they its own.
    guard = for {TerminalRequests, guard, _, _} <- children, do: guard
    retry = give_up(guard)
    assert {503, _} = told(socket)
    assert {503, _} = told(ask(ctx, request(ctx, %{"command" => "wc -l plums.txt"})))
    send(hd(guard), retry)
    assert ended(card) == {:unanswered, nil, :lost}
    for _ <- 1..3, do: send(hd(guard), give_up(guard))
    assert %{child: _again} = :sys.get_state(hd(guard))
    assert is_pid(Process.whereis(TerminalRequests))
    assert Supervisor.which_children(Runtime) == children
  end

  # Its store is there before it starts, as on a computer with a coding CLI.
  defp runtime(ctx) do
    before = Application.fetch_env(:fermix_core, :harness)
    previous = System.get_env("FERMIX_HOME")
    System.put_env("FERMIX_HOME", ctx.home)
    Application.put_env(:fermix_core, :harness, [])

    on_exit(fn ->
      with {:ok, value} <- before, do: Application.put_env(:fermix_core, :harness, value)
      if before == :error, do: Application.delete_env(:fermix_core, :harness)

      if previous,
        do: System.put_env("FERMIX_HOME", previous),
        else: System.delete_env("FERMIX_HOME")
    end)

    store = {MachineStore, name: nil, path: MachineStore.path(ctx.home), open?: true}
    start_supervised!(Supervisor.child_spec(store, id: :first))
    :ok = stop_supervised(:first)
    start_supervised!(Runtime)
    Supervisor.which_children(Runtime)
  end

  # Ends what the guard owns as its supervisor does once its limit is spent, and
  # answers with what the guard waits to be told.
  defp give_up([guard]) do
    %{child: tree} = :sys.get_state(guard)
    1 = :erlang.trace(guard, true, [:receive])
    :ok = Supervisor.stop(tree, :shutdown)
    assert_receive {:trace, ^guard, :receive, {:EXIT, ^tree, :shutdown}}
    1 = :erlang.trace(guard, false, [:receive])
    assert %{retry: token} = :sys.get_state(guard)
    {:retry, token}
  end

  # --- another request of the same words ---------------------------------------------

  # Any program of the account can ask first, in the words of a real request. So can
  # Claude Code itself, where its hook runs twice or two open calls ask the same.
  test "the second to ask the same gets no card, and no answer is reported as its", ctx do
    %{socket: forged, card: card} = waiting(ctx)
    assert_receive {:telemetry, @event, _, %{state: :asked}}
    # A tenth of a second apart, ten times.
    real = ask(ctx, request(ctx))
    looks(10)
    assert no_card() == :already_asked
    refute_received {:scheduled, _, _, 100}
    # The terminal asks its person, as ever.
    assert told(real) == {200, %{}}
    assert questions(ctx) == 1

    # The owner's answer goes to the one that came first. Claude Code never had it,
    # so its record has nothing of it, and the owner is not told that it was taken.
    answer = answer(ctx, card, "allow_once")
    assert told(forged) == {200, decision(@allow)}
    unconfirmed(ctx, answer, card)
    looks(600, 1_000)
    assert ended(card) == {:unanswered, nil, :unconfirmed}

    # The real one could ask again and be heard.
    again = ask(ctx, request(ctx))
    assert_receive {:coding_terminal_request, %{state: :open, decision_id: next}}
    assert next != card
    :ok = :gen_tcp.close(again)
  end

  # Whatever goes while it waits for the first one's end, it had no card.
  for {gone, reason} <- [script: :hung_up, door: :door_closed, holder: :holder_unavailable] do
    test "one that waits to ask the same is over as soon as the #{gone} goes", ctx do
      first = waiting(ctx)
      assert_receive {:telemetry, @event, _, %{state: :asked}}
      %{socket: socket, conn: conn} = behind(ctx, first)
      down = WatchedProcess.monitor!(conn)
      goes(ctx, unquote(gone), socket)
      assert no_card() == unquote(reason)
      assert_receive {:DOWN, ^down, :process, _, _}
      if unquote(gone) != :script, do: assert({503, %{"error" => _}} = told(socket))
      refute_received {:scheduled, ^conn, _, _}
      assert questions(ctx) == 1
    end
  end

  defp goes(_ctx, :script, socket), do: :ok = :gen_tcp.close(socket)
  defp goes(_ctx, :door, _socket), do: :ok = stop_supervised(TerminalDoor)
  defp goes(ctx, :holder, _socket), do: Process.exit(ctx.holder, :kill)

  test "one that forged a request and left does not stand in the real one's way", ctx do
    %{socket: forged, card: card} = waiting(ctx)
    :ok = :gen_tcp.close(forged)
    looks(20)
    assert ended(card) == {:unanswered, nil, :hung_up}
    _real = ask(ctx, request(ctx))
    assert_receive {:coding_terminal_request, %{state: :open}}
  end

  test "a card whose call is no longer the only one of its kind ends unanswered", ctx do
    %{socket: socket, card: card} = waiting(ctx)
    TerminalSession.write!(ctx, [call(ctx), call(ctx, @other)])
    answer = answer(ctx, card, "allow_once")
    assert told(socket) == {200, %{}}
    assert Task.await(answer, @answer_ms) == {:error, :outcome_unknown}
    assert ended(card) == {:unanswered, nil, :several_calls}
  end

  # --- an app's no that Claude Code did not have, or may have --------------------------

  # The owner allowed the call in the terminal, where it ran and failed by itself.
  defp failed(ctx, id) do
    of_its_own = %{"type" => "tool_result", "content" => "Exit code 1", "is_error" => true}
    message = %{"role" => "user", "content" => [Map.put(of_its_own, "tool_use_id", id)]}
    TerminalSession.result(ctx, :allowed_in_terminal, id, %{"message" => message})
  end

  # How the result of call `id` reads in the session's history, as an app has it.
  defp reads(ctx, id) do
    task = %{agent: "claude", task_id: ctx.task_id, native_id: ctx.native_id, cwd: ctx.folder}
    key = %{key: :crypto.strong_rand_bytes(32), aad: "one-owner"}
    opts = [claude_config_dir: ctx.profile, reference: key]
    task = Map.put(task, :source_path, ctx.path)
    {:ok, page} = History.page(task, :phone, %{}, opts)
    {:ok, items} = TerminalCards.denied(Map.put(ctx.scope, :store, ctx.store), task, page.items)
    [status] = for %{kind: "tool_result", item_id: ^id} = item <- items, do: item.status
    status
  end

  # An app's no is taken for the card while its connection has yet to read what came
  # before that.
  defp denied_behind(ctx, %{conn: conn, card: card}, before) do
    true = :erlang.suspend_process(conn)
    before.()
    answer = answer(ctx, card, "deny")
    assert_receive {:coding_terminal_request, %{state: :answered, decision_id: ^card}}
    answer
  end

  test "a no that Claude Code was not told leaves its call to read as it ended", ctx do
    ways = [
      several_calls: &TerminalSession.write!(ctx, [&1.line, call(ctx, @other, &1.input)]),
      limit: &send(&1.conn, &1.limit),
      door_closed: &Process.exit(&1.conn, :shutdown)
    ]

    for {{reason, before}, n} <- Enum.with_index(ways) do
      input = %{"command" => "wc -l row-#{n}.txt"}
      id = "toolu_01Pears000000000000002#{n}"
      waiting = Map.merge(waiting(ctx, input), %{input: input, line: call(ctx, id, input)})
      answer = denied_behind(ctx, waiting, fn -> before.(waiting) end)
      true = :erlang.resume_process(waiting.conn)
      {_status, said} = told(waiting.socket)
      refute is_map_key(said, "hookSpecificOutput")
      assert Task.await(answer, @answer_ms) == {:error, :outcome_unknown}
      assert ended(waiting.card) == {:unanswered, nil, reason}
      TerminalSession.write!(ctx, [waiting.line, failed(ctx, id)])
      assert {reason, reads(ctx, id)} == {reason, "failed"}
    end

    assert denied(ctx) == []
  end

  test "so does one that the script was not there to take", ctx do
    %{socket: socket, conn: conn, card: card} = waiting = waiting(ctx)
    answer = denied_behind(ctx, waiting, fn -> :ok end)
    :ok = :gen_tcp.close(socket)
    true = :erlang.resume_process(conn)
    looks(20)
    assert Task.await(answer, @answer_ms) == {:error, :outcome_unknown}
    assert ended(card) == {:unanswered, nil, :hung_up}
    TerminalSession.write!(ctx, [call(ctx), failed(ctx, @call)])
    assert reads(ctx, @call) == "failed"
  end

  # The message that makes the call was there, and never a word of what came of it.
  test "a no that Claude Code was told is its call's where nothing says more of it", ctx do
    %{socket: socket, card: card} = waiting(ctx)
    answer = answer(ctx, card, "deny")
    assert told(socket) == {200, decision(@deny)}
    unconfirmed(ctx, answer, card)
    TerminalSession.write!(ctx, call(ctx))
    looks(600, 1_000)
    assert ended(card) == {:unanswered, nil, :unconfirmed}
    TerminalSession.write!(ctx, failed(ctx, @call))
    assert reads(ctx, @call) == "declined"
  end

  test "and is no call's where the record did not say which of them it was", ctx do
    %{socket: socket, card: card} = waiting(ctx)
    answer = answer(ctx, card, "deny")
    assert told(socket) == {200, decision(@deny)}
    unconfirmed(ctx, answer, card)
    looks(600, 1_000)
    assert ended(card) == {:unanswered, nil, :unconfirmed}
    TerminalSession.write!(ctx, [call(ctx), failed(ctx, @call)])
    assert reads(ctx, @call) == "failed"

    # Two calls ask the same once the answer went out, so nothing can tell this one.
    plums = %{"command" => "wc -l plums.txt"}
    ids = ["toolu_01Pears0000000000000003", @other]
    %{socket: socket, conn: conn, card: card} = waiting(ctx, plums)
    answer = answer(ctx, card, "deny")
    assert told(socket) == {200, decision(@deny)}
    TerminalSession.write!(ctx, for(id <- ids, do: call(ctx, id, plums)))
    look_of(conn, 100)
    assert Task.await(answer, @answer_ms) == {:error, :outcome_unknown}
    assert ended(card) == {:unanswered, nil, :several_calls}
    TerminalSession.write!(ctx, for(id <- ids, do: failed(ctx, id)))
    assert for(id <- ids, do: reads(ctx, id)) == ["failed", "failed"]
  end

  # --- no card ----------------------------------------------------------------------

  # A line can be there before the request too, as with a hook that runs before each call.
  test "one of two open calls that ask the same gets no card", ctx do
    TerminalSession.write!(ctx, [call(ctx), call(ctx, @other)])
    assert refused(ctx, request(ctx)) == :several_calls
    assert questions(ctx) == 0

    # With the first of them over, the other is the only one it can be.
    TerminalSession.write!(ctx, TerminalSession.result(ctx, :declined, @call))
    %{card: card} = waiting(ctx)
    TerminalSession.write!(ctx, began(ctx, @other))
    look(1_000)
    assert ended(card) == {:allowed, :terminal, nil}
  end

  # Its own call is in the helper's record: here is one of the session's that asks the
  # same, and it is not that one's request.
  test "nor does one of the session's helpers, whose request says that it is one's", ctx do
    TerminalSession.write!(ctx, call(ctx))
    assert refused(ctx, TerminalSession.helper_request(ctx, "Bash", @input)) == :subagent
  end

  # Claude Code asks a hook of `claude -p` too, about a call it would else refuse at once,
  # and with the same words. Only the lines of the turn say that nobody is there to ask,
  # and no line of an earlier turn does.
  test "nor does a run with no terminal, though the session's last turn was in one", ctx do
    assert %{socket: socket, card: card} = waiting(ctx)
    TerminalSession.write!(ctx, began(ctx))
    look(1_000)
    assert ended(card) == {:allowed, :terminal, nil}
    assert told(socket) == {200, %{}}
    assert_received {:telemetry, @event, _, %{state: :asked}}

    for {entry, n} <- Enum.with_index(["sdk-cli", "claude-desktop", "", nil]) do
      turn = "turn-#{n}"
      TerminalSession.write!(ctx, turn(ctx, turn, %{"entrypoint" => entry}))
      asked = Map.put(request(ctx, %{"command" => "wc -l row-#{n}.txt"}), "prompt_id", turn)
      assert {entry, refused(ctx, asked)} == {entry, :no_terminal}
    end

    assert questions(ctx) == 1

    # The same session in a terminal again.
    TerminalSession.write!(ctx, turn(ctx, "again", %{}))
    %{socket: socket} = waiting(ctx, @rows, %{"prompt_id" => "again"})
    :ok = :gen_tcp.close(socket)
  end

  # The line of a prompt that opens turn `id`.
  defp turn(ctx, id, said) do
    of = %{"promptId" => id, "turnPromptId" => id}
    TerminalSession.prompt(ctx, "prompt-" <> id, "And the plums", Map.merge(of, said))
  end

  # A word on where the turn runs is needed, and none is made up from other lines.
  test "nor does one whose turn the record does not have", ctx do
    unknown = "5d21c08e-9b64-4f7a-8e13-b0c6a4f9d752"
    assert refused(ctx, Map.put(request(ctx), "prompt_id", unknown)) == :turn_not_found
    assert refused(ctx, Map.delete(request(ctx), "prompt_id")) == :turn_unnamed

    # A helper's line is none of the session's, and other lines only name the turn.
    helper = turn(ctx, unknown, %{"isSidechain" => true})
    named = turn(ctx, "another", %{"parentPromptId" => unknown})
    TerminalSession.write!(ctx, [helper, named])
    assert refused(ctx, Map.put(request(ctx), "prompt_id", unknown)) == :turn_not_found
    assert questions(ctx) == 0
    refute_received {:scheduled, _, _, _}
  end

  # A session that was ended while a call that only reads ran has no result of it.
  test "an open call of an earlier turn is not the one that is asked for", ctx do
    turn = "5d21c08e-9b64-4f7a-8e13-b0c6a4f9d752"
    TerminalSession.write!(ctx, [call(ctx, @other, @rows), turn(ctx, turn, %{})])
    %{socket: socket, card: card} = waiting(ctx, @rows, %{"prompt_id" => turn})
    TerminalSession.write!(ctx, call(ctx, @call, @rows))
    answer = answer(ctx, card, "deny")
    assert told(socket) == {200, decision(@deny)}
    TerminalSession.write!(ctx, TerminalSession.result(ctx, :denied_by_hook, @call))
    look()
    assert Task.await(answer, @answer_ms) == {:ok, %{accepted: true}}
    assert ended(card) == {:denied, :app, nil}
    assert denied(ctx) == [@call]
  end

  # A session compacted or gone on with in the middle of a turn: its prompt is far back, or
  # nowhere, and a result of the turn is a line of it as well.
  test "a turn is known by any line of it, and by one that is behind MiB of others", ctx do
    turn = "5d21c08e-9b64-4f7a-8e13-b0c6a4f9d752"
    of = %{"promptId" => turn, "entrypoint" => "cli"}
    TerminalSession.write!(ctx, TerminalSession.result(ctx, :allowed_by_rule, @other, of))
    wide = %{"type" => "attachment", "text" => String.duplicate("p", 700_000)}
    TerminalSession.write!(ctx, List.duplicate(Jason.encode!(wide) <> "\n", 5))
    assert %{card: card} = waiting(ctx, @input, %{"prompt_id" => turn})
    TerminalSession.write!(ctx, began(ctx))
    look(1_000)
    assert ended(card) == {:allowed, :terminal, nil}
  end

  # Whoever writes to the door can write any length. What names a session, a record, a
  # tool or a helper is refused before it is looked up where no real one is so long.
  test "nor a request that says a name longer than any, which is not looked up", ctx do
    unknown = %{request(ctx) | "session_id" => "no-session-of-this-list"}

    for {field, most, within} <- [
          {"transcript_path", 4_096, :unknown_session},
          {"session_id", 128, :unknown_session},
          {"tool_name", 256, :unknown_session},
          {"prompt_id", 128, :unknown_session},
          {"agent_id", 128, :subagent}
        ] do
      named = &Map.put(unknown, field, "/" <> String.duplicate("p", &1 - 1))
      assert {field, refused(ctx, named.(most))} == {field, within}
      assert {field, refused(ctx, named.(most + 1))} == {field, :malformed}

      for odd <- ["", 7, ["p"]],
          do: assert({field, refused(ctx, %{named.(1) | field => odd})} == {field, :malformed})
    end
  end

  # To look for the links in this one takes longer than the test waits.
  test "nor one that names a path of 400,000 folders, and it is told so at once", ctx do
    long = String.duplicate("/p", 400_000) <> ".jsonl"
    assert refused(ctx, %{request(ctx) | "transcript_path" => long}) == :malformed
  end

  # Why a request that is told `{}` got no card.
  defp refused(ctx, request) do
    socket = ask(ctx, request)
    reason = no_card()
    assert told(socket) == {200, %{}}
    over(socket)
    reason
  end

  test "nor a request that is no session's of Fermix's, or that it may not show", ctx do
    TerminalSession.write!(ctx, call(ctx))
    own = request(ctx)
    refused = &{{200, %{}}, refused(ctx, &1)}

    # What it was, and what it was not.
    assert refused.(%{}) == {{200, %{}}, :malformed}
    assert refused.(%{own | "hook_event_name" => "PreToolUse"}) == {{200, %{}}, :malformed}
    assert refused.(%{own | "tool_input" => "wc"}) == {{200, %{}}, :malformed}
    unasked = refused.(%{own | "tool_name" => "AskUserQuestion"})
    assert unasked == {{200, %{}}, :invalid_question}
    long = %{"command" => String.duplicate("wc pears; ", 60_000)}
    assert refused.(%{own | "tool_input" => long}) == {{200, %{}}, :too_long_to_show}

    # A request may name any file. Only the session's own record is read.
    other = TerminalSession.add!(ctx, "7b0c2f1a-0000-4e19-9a52-000000000001", approved: false)
    File.write!(other.path, File.read!(ctx.path))
    assert refused.(%{own | "transcript_path" => other.path}) == {{200, %{}}, :other_record}
    outside = Path.join(ctx.folder, Path.basename(ctx.path))
    File.write!(outside, File.read!(ctx.path))
    assert refused.(%{own | "transcript_path" => outside}) == {{200, %{}}, :other_record}

    assert refused.(request(other)) == {{200, %{}}, :not_approved}
    TerminalSession.change!(ctx, "UPDATE coding_tasks SET archived=1")
    assert refused.(own) == {{200, %{}}, :archived}
    TerminalSession.change!(ctx, "UPDATE coding_tasks SET archived=0")
    TerminalSession.change!(ctx, "UPDATE coding_threads SET holder='managed'")
    assert refused.(own) == {{200, %{}}, :fermix_turn}
    refute_received {:look_again, _}
    assert questions(ctx) == 0
  end

  # What the list does with the file is the list's to say, as with any that changed.
  test "a session that is not listed yet is listed by the record its request names", ctx do
    id = "7b0c2f1a-0000-4e19-9a52-000000000009"
    path = Path.join(Path.dirname(ctx.path), id <> ".jsonl")
    File.write!(path, "{}\n")
    named = &%{request(ctx) | "session_id" => id, "transcript_path" => &1}

    # None is looked for where the named one is no record of this account's.
    for other <- ["/elsewhere/" <> id <> ".jsonl", Path.rootname(path), "/barn\0/p.jsonl"] do
      assert refused(ctx, named.(other)) == :unknown_session
      refute_received {:look_again, _}
    end

    assert refused(ctx, named.(path)) == :unknown_session
    {:ok, real} = PathPolicy.resolve_links(path)
    assert_receive {:look_again, ^real}
  end

  test "a record that is gone gives no card, and ends one there is", ctx do
    %{socket: socket, card: card} = waiting(ctx)
    text = File.read!(ctx.path)
    SafeRm.rm!(ctx.path)
    look(1_000)
    assert told(socket) == {200, %{}}
    assert ended(card) == {:unanswered, nil, :record_unreadable}
    assert_received {:telemetry, @event, _, %{state: :asked}}
    assert told(ask(ctx, request(ctx))) == {200, %{}}
    assert no_card() == :record_unavailable

    # One that holds no prompt names no turn for a card to be under.
    [_prompt, ""] = String.split(text, "\n")
    File.write!(ctx.path, TerminalSession.result(ctx, :allowed_by_rule, @other))
    assert told(ask(ctx, request(ctx))) == {200, %{}}
    assert no_card() == :no_turn
  end

  test "what is no request is refused, and its story ends there", ctx do
    assert {400, _} = told(ask(ctx, "pears"))
    assert no_card() == :malformed
  end

  test "the log says why there is no card, and nothing of what was asked", ctx do
    Logger.put_module_level(ClaudeTerminalRequest, :debug)
    on_exit(fn -> Logger.delete_module_level(ClaudeTerminalRequest) end)

    log =
      capture_log(fn ->
        assert told(ask(ctx, %{request(ctx) | "tool_name" => "AskUserQuestion"})) == {200, %{}}
        assert no_card() == :invalid_question
        assert {400, _} = told(ask(ctx, "wc -l pears.txt"))
        assert no_card() == :malformed
        %{socket: socket} = waiting(ctx)
        TerminalSession.write!(ctx, began(ctx))
        look(1_000)
        assert told(socket) == {200, %{}}
        over(socket)
      end)

    assert log =~ "no card: :invalid_question"
    assert log =~ "no card: :malformed"
    for word <- ["pears", "wc -l", ctx.native_id, "orchard"], do: refute(log =~ word)
  end
end
