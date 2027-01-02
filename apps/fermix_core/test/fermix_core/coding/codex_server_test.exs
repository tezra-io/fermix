defmodule FermixCore.Coding.CodexServerTest do
  @moduledoc """
  The connection to the server that the owner's Codex terminals share, from a request there
  to the answer of an app and back. The server is a stand-in of the test's, the holder, the
  store and the session's row are real. The test delivers each look and each time that is
  up, so no clock is waited for.
  """
  # async: false: a test reads the whole log for words that must not be in it.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.CodexServer
  alias FermixCore.Coding.Executor.TerminalRequests
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodexTerminals
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.TelemetryCapture

  @moduletag :capture_log
  @event [:fermix, :code, :terminal_request]
  @thread "thread-orchard"
  @scope %{home: "home1", owner: "owner"}
  @wood "Should the shelf be pine or oak?"
  @arrival_ms 10_000

  setup do
    # What it says as it ends and starts again is no warning.
    Logger.put_module_level(CodexServer, :info)
    on_exit(fn -> Logger.delete_module_level(CodexServer) end)
    store = CodingStore.start!()
    registry = :"codex-server-#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    ctx = %{store: store, registry: registry, home: CodexTerminals.home!()}
    ctx = Map.merge(ctx, listed!(ctx))
    TelemetryCapture.attach([@event], task_id: ctx.task_id)
    :ok = TerminalRequests.listen(@scope, registry: registry)
    Map.put(ctx, :holder, holder!(ctx))
  end

  # A session that Codex lists, in a folder the owner approved.
  defp listed!(ctx) do
    {:ok, executor} = MachineStore.operation(:executor_id, server: ctx.store)
    folder = SafeRm.make_tmp_dir!("codex-server")
    on_exit(fn -> SafeRm.rm_rf!(folder) end)
    source = Map.merge(@scope, %{vendor: "codex", generation: "binding1", executor_id: executor})
    ctx = Map.merge(ctx, %{source: source, folder: folder})
    {:ok, :active} = catalog(ctx, {:activate, Map.put(source, :account_id, "account")})

    row = %{
      native_id: @thread,
      title: "Build a shelf",
      cwd: folder,
      root: folder,
      agent: "codex",
      source: "cli",
      model: "native_model",
      holder: "idle",
      updated_at: 1,
      project_id: "checkout",
      folder_id: "folder",
      source_path: Path.join(folder, @thread),
      stamp: "seen",
      archived: false
    }

    {:ok, 1} = catalog(ctx, {:page, source, [row], nil, :complete})
    {:ok, :approved} = catalog(ctx, {:grant, source, "folder", 1})
    %{source: source, folder: folder, task_id: row(ctx).task_id}
  end

  defp catalog(ctx, op), do: MachineStore.operation({:catalog, op}, server: ctx.store)

  defp row(ctx) do
    {:ok, %{rows: [row]}} = catalog(ctx, {:list, ctx.source, %{}})
    row
  end

  defp holder!(ctx) do
    opts = [name: nil, store: ctx.store, registry: ctx.registry]
    start_supervised!({TerminalRequests, opts}, restart: :temporary)
  end

  # Its looks and its times come to the test, which sends each when it is due.
  defp server!(ctx, opts \\ []) do
    test = self()

    own = [
      name: nil,
      store: ctx.store,
      holder: ctx.holder,
      sources: fn -> [%{dir: ctx.home}] end,
      enabled?: fn -> true end,
      linked?: false,
      home: "/orchard",
      now: fn -> 1_000 end,
      schedule: fn message, ms -> send(test, {:scheduled, self(), message, ms}) end
    ]

    spec = %{id: CodexServer, start: {CodexServer, :start_link, [Keyword.merge(own, opts)]}}
    start_supervised!(Map.put(spec, :restart, :temporary))
  end

  # A look, done once this returns.
  defp look(server) do
    assert_receive {:scheduled, ^server, {:look, token}, 5_000}, @arrival_ms
    send(server, {:look, token})
    :sys.get_state(server)
    server
  end

  defp status(type), do: %{"type" => type, "activeFlags" => []}

  # The server's side of a connection, up to where it is told of what the session does.
  defp greeted!(connection, threads \\ [@thread]) do
    CodexTerminals.reply!(connection, "initialize", %{"userAgent" => "codex"})
    CodexTerminals.called!(connection, "initialized")
    CodexTerminals.reply!(connection, "thread/loaded/list", %{"data" => threads})
    connection
  end

  # The session is at work there, with `asked` the newest of its items.
  defp at_work!(connection, asked) do
    thread = %{"id" => @thread, "parentThreadId" => nil, "ephemeral" => false}
    thread = Map.put(thread, "status", status("active"))
    greeted!(connection)
    CodexTerminals.reply!(connection, "thread/read", %{"thread" => thread})
    CodexTerminals.reply!(connection, "thread/resume", %{"thread" => thread})
    said = %{"type" => "userMessage", "id" => "said-1", "content" => []}
    data = for item <- asked ++ [said], do: %{"turnId" => "turn-1", "item" => item}
    CodexTerminals.reply!(connection, "thread/items/list", %{"data" => data})
    connection
  end

  defp connected!(server, asked \\ []) do
    look(server)
    at_work!(CodexTerminals.connection!(), asked)
  end

  defp request(id, more \\ %{}) do
    params = %{
      "kind" => "command",
      "threadId" => @thread,
      "turnId" => "turn-1",
      "itemId" => "c1",
      "command" => "wc -l plums.txt",
      "availableDecisions" => ["accept", "cancel"]
    }

    %{
      "id" => id,
      "method" => "item/commandExecution/requestApproval",
      "params" => Map.merge(params, more)
    }
  end

  defp resolved(id) do
    params = %{"threadId" => @thread, "requestId" => id}
    %{"method" => "serverRequest/resolved", "params" => params}
  end

  defp told!(state) do
    assert_receive {:coding_terminal_request, %{state: ^state} = told}, @arrival_ms
    told
  end

  defp open(ctx) do
    assert {:ok, view} = TerminalRequests.open(ctx.holder, @scope, ctx.task_id)
    view
  end

  # An app's answer, which waits until it is known what came of it.
  defp answering(ctx, kind, answers \\ []) do
    %{cards: [card]} = open(ctx)

    req = %{
      "type" => "coding_answer",
      "task_id" => ctx.task_id,
      "turn_id" => card.turn_id,
      "decision_id" => card.decision_id,
      "digest" => card.digest,
      "choice_id" => Enum.find(card.choices, &(&1.kind == kind)).id,
      "request_id" => "answer-1",
      "answers" => answers
    }

    Task.async(fn -> TerminalRequests.answer(ctx.holder, @scope, "phone", req) end)
  end

  # Waits until the process has closed its connection.
  defp let_go!(server) do
    with %{socket: %{conn: conn}} <- :sys.get_state(server) do
      ref = conn |> Mint.HTTP.get_socket() |> Port.monitor()
      assert_receive {:DOWN, ^ref, :port, _port, _reason}, @arrival_ms
      assert %{socket: nil} = :sys.get_state(server)
    end
  end

  describe "a session in a terminal" do
    test "asks in Code too, and an app's answer is the reply to it", ctx do
      CodexTerminals.serve!(ctx.home)
      connection = connected!(server!(ctx))
      CodexTerminals.say(connection, request(7))
      told = told!(:open)
      assert told.task_id == ctx.task_id
      assert %{cards: [%{kind: "command", detail: "wc -l plums.txt"} = card]} = open(ctx)
      assert Enum.map(card.choices, & &1.kind) == ~w(allow_once deny)
      row = row(ctx)
      assert {row.activity, row.allowed_actions} == {"needs_answer", ~w(open history answer fork)}

      answer = answering(ctx, "allow_once")
      assert CodexTerminals.answer!(connection, 7) == %{"decision" => "accept"}
      CodexTerminals.say(connection, resolved(7))
      assert Task.await(answer, @arrival_ms) == {:ok, %{accepted: true}}
      assert %{outcome: :allowed, by: :app} = told!(:ended)
      assert row(ctx).activity != "needs_answer"

      assert_receive {:telemetry, @event, _, %{state: :asked, vendor: "codex"}}, @arrival_ms
      assert_receive {:telemetry, @event, _, %{state: :held}}, @arrival_ms
      assert_receive {:telemetry, @event, _, %{state: :ended, by: :app}}, @arrival_ms
    end

    test "can be answered there, and an app that is late hears so", ctx do
      CodexTerminals.serve!(ctx.home)
      server = server!(ctx)
      connection = connected!(server)
      CodexTerminals.say(connection, request(7))
      told!(:open)
      CodexTerminals.say(connection, resolved(7))
      assert_receive {:scheduled, ^server, {:timer, _, {:closing, _}} = closing, 1_000}, 10_000
      assert {:error, :already_resolved} = ctx |> answering("deny") |> Task.await(@arrival_ms)
      send(server, closing)
      assert %{outcome: :allowed, by: :terminal} = told!(:ended)
    end

    test "asks a question while it works, which a message of the owner's answers", ctx do
      CodexTerminals.serve!(ctx.home)
      asked = [%{"title" => @wood, "options" => ["Pine", "Oak"]}]
      item = %{"type" => "agentMessage", "id" => "q1", "delivery" => "async"}
      connection = connected!(server!(ctx), [Map.put(item, "questions", asked)])
      told!(:open)
      assert %{cards: [%{kind: "question", fields: [field]}]} = open(ctx)
      assert {field.label, field.free_text} == {@wood, true}
      answers = [%{"field_id" => field.field_id, "value" => "Neither, use ash"}]
      answer = answering(ctx, "submit", answers)
      steered = CodexTerminals.reply!(connection, "turn/steer", %{"turnId" => "turn-1"})
      assert steered["params"]["expectedTurnId"] == "turn-1"
      assert [%{"text" => text}] = steered["params"]["input"]
      assert text =~ @wood and text =~ "Neither, use ash"
      assert Task.await(answer, @arrival_ms) == {:ok, %{accepted: true}}
    end

    # The two cards of one turn stand side by side, though they ask the same.
    test "can ask for the same thing twice at once", ctx do
      CodexTerminals.serve!(ctx.home)
      connection = connected!(server!(ctx))
      CodexTerminals.say(connection, [request(7), request(8, %{"itemId" => "c2"})])
      told!(:open)
      told!(:open)
      assert %{cards: [_, _]} = open(ctx)
    end
  end

  describe "the server" do
    test "is looked for every five seconds, and none is usual", ctx do
      log =
        capture_log(fn ->
          server = ctx |> server!() |> look() |> look()
          CodexTerminals.serve!(ctx.home)
          look(server)
          assert is_pid(CodexTerminals.connection!())
          :ok = stop_supervised!(CodexServer)
        end)

      assert log == ""
    end

    test "that goes ends its cards, and is found again with what still waits", ctx do
      log =
        capture_log(fn ->
          CodexTerminals.serve!(ctx.home)
          server = server!(ctx)
          connection = connected!(server)
          CodexTerminals.say(connection, request(7))
          told!(:open)
          CodexTerminals.hang_up(connection)
          assert %{outcome: :unanswered} = told!(:ended)
          assert open(ctx).cards == []

          again = connected!(server)
          CodexTerminals.say(again, request(7))
          told!(:open)
          assert [_one] = open(ctx).cards
          # Right again is a connection that has stood for a minute.
          for _look <- 1..13, do: look(server)
          :ok = stop_supervised!(CodexServer)
        end)

      assert log =~ "Codex's server for the owner's terminals has ended"
      assert log =~ "can be shown in Code again"
      for words <- ["plums", @thread, "turn-1"], do: refute(log =~ words)
    end

    test "that refuses is told of once as it starts, and once as it ends", ctx do
      log =
        capture_log(fn ->
          CodexTerminals.serve!(ctx.home, answer: 403)
          server = server!(ctx)

          for _look <- 1..3 do
            look(server)
            assert_receive {:codex_door, _door, _asked}, @arrival_ms
            let_go!(server)
          end

          CodexTerminals.end!()
          CodexTerminals.serve!(ctx.home)
          connected!(server)
          for _look <- 1..14, do: look(server)
          :ok = stop_supervised!(CodexServer)
        end)

      assert length(String.split(log, "cannot be shown in Code")) == 2
      assert log =~ "{:upgrade_refused, 403}"
      assert length(String.split(log, "can be shown in Code again")) == 2
    end

    # Every card begins anew with each connection, and each alerts.
    test "that goes wrong again and again is looked for less and less often", ctx do
      wrong = fn server ->
        connection = CodexTerminals.connection!()
        greeted!(connection, [])
        CodexTerminals.push(connection, [{:text, "plums"}])
        CodexTerminals.over!(connection)
        :sys.get_state(server).wait
      end

      log =
        capture_log(fn ->
          CodexTerminals.serve!(ctx.home)
          server = server!(ctx)

          waits =
            for _time <- 1..3 do
              for _left_out <- 1..:sys.get_state(server).wait//1,
                  do: assert(%{socket: nil} = server |> look() |> :sys.get_state())

              look(server)
              wrong.(server)
            end

          assert waits == [0, 1, 3]
          # One that has stood for a minute starts that over.
          for _left_out <- 1..3, do: look(server)
          look(server)
          connection = greeted!(CodexTerminals.connection!(), [])
          for _look <- 1..13, do: look(server)
          CodexTerminals.push(connection, [{:text, "plums"}])
          CodexTerminals.over!(connection)
          assert :sys.get_state(server).wait == 0
          :ok = stop_supervised!(CodexServer)
        end)

      assert length(String.split(log, ":not_readable")) == 3
    end

    test "that does not take the connection in time is let go of", ctx do
      CodexTerminals.serve!(ctx.home, answer: :never)
      server = server!(ctx)
      look(server)
      assert_receive {:codex_door, _door, _asked}, @arrival_ms
      assert_receive {:scheduled, ^server, {:timer, _, :upgrade} = late, 5_000}, @arrival_ms
      log = capture_log(fn -> send(server, late) && :sys.get_state(server) end)
      assert log =~ ":no_upgrade"
      assert %{socket: nil} = :sys.get_state(server)
    end

    test "that misses a reply, or says what cannot be read, is let go of", ctx do
      CodexTerminals.serve!(ctx.home)
      server = server!(ctx)
      look(server)
      connection = CodexTerminals.connection!()
      CodexTerminals.called!(connection, "initialize")
      assert_receive {:scheduled, ^server, {:timer, _, {:reply, _}} = late, 10_000}, @arrival_ms
      send(server, late)
      CodexTerminals.over!(connection)

      connection = connected!(server)
      # A time of the connection before this one says nothing of this one.
      send(server, late)
      CodexTerminals.say(connection, request(7))
      told!(:open)
      CodexTerminals.push(connection, [{:text, "plums"}])
      CodexTerminals.over!(connection)
      told!(:ended)
    end

    test "is let go of while Code is off, and never looked for from a linked computer", ctx do
      CodexTerminals.serve!(ctx.home)
      on = :counters.new(1, [])
      :counters.put(on, 1, 1)
      server = server!(ctx, enabled?: fn -> :counters.get(on, 1) == 1 end)
      connection = connected!(server)
      CodexTerminals.say(connection, request(7))
      told!(:open)
      :counters.put(on, 1, 0)
      look(server)
      CodexTerminals.over!(connection)
      assert %{outcome: :unanswered} = told!(:ended)
      look(server)
      assert %{socket: nil} = :sys.get_state(server)

      :ok = stop_supervised!(CodexServer)
      linked = ctx |> server!(linked?: true) |> look()
      assert %{socket: nil} = :sys.get_state(linked)
    end

    test "is not looked for while the list of sessions is not there to ask", ctx do
      sources = fn -> exit({:noproc, {GenServer, :call, [:index, :watched, 5_000]}}) end
      server = ctx |> server!(sources: sources) |> look()
      assert %{socket: nil, trouble: nil} = :sys.get_state(server)
    end
  end

  test "a holder that starts anew is handed what still waits", ctx do
    CodexTerminals.serve!(ctx.home)
    name = :"codex-holder-#{System.unique_integer([:positive])}"
    named = [name: name, store: ctx.store, registry: ctx.registry]
    first = start_supervised!(Supervisor.child_spec({TerminalRequests, named}, id: :first))
    server = server!(ctx, holder: name)
    connection = connected!(server)
    CodexTerminals.say(connection, request(7))
    told!(:open)
    assert %{watching: {^first, _ref}} = :sys.get_state(server)

    :ok = stop_supervised!(:first)
    start_supervised!(Supervisor.child_spec({TerminalRequests, named}, id: :second))
    look(server)
    told!(:open)
    assert {:ok, %{cards: [_one]}} = TerminalRequests.open(name, @scope, ctx.task_id)
  end

  test "nothing of what is asked is in what a crash or a look at the process shows", ctx do
    CodexTerminals.serve!(ctx.home)
    server = server!(ctx)
    connection = connected!(server)
    CodexTerminals.say(connection, request(7))
    told!(:open)
    shown = inspect(:sys.get_status(server), limit: :infinity, printable_limit: :infinity)
    assert shown =~ "asks: 1"
    for words <- ["plums", @thread, "turn-1"], do: refute(shown =~ words)

    shown = CodexServer.format_status(%{message: request(7), state: :sys.get_state(server)})
    refute inspect(shown, limit: :infinity) =~ "plums"
  end
end
