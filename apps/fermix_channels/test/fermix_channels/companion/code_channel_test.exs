defmodule FermixChannels.Companion.CodeChannelTest do
  use ExUnit.Case, async: true
  alias FermixChannels.Companion.Endpoint
  alias FermixChannels.Companion.Inbox
  alias FermixChannels.Gateway
  alias FermixChannels.Gateway.Message
  alias FermixChannels.Gateway.Queue
  alias FermixChannels.Mobile.MediaStore
  alias FermixCore.AgentLoop
  alias FermixCore.Agents.MainAgent
  alias FermixCore.Coding.AppWords
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Attachments
  alias FermixCore.Coding.Executor.Execution
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.TerminalRequests
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Home.Alert
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Computers.Outcome
  alias FermixCore.Harness.Continuation
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Memory.Repo
  alias FermixCore.Providers.Telemetry, as: ProviderTelemetry
  alias FermixTestSupport.CodeNotices
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.ParentProcess
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.TerminalSession
  alias FermixTestSupport.WireSchema

  @schema Application.app_dir(:fermix_core, "priv/companion/coding.schema.json")
          |> File.read!()
          |> Jason.decode!()
  @golden Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_replies.jsonl")
          |> File.read!()
          |> String.split("\n", trim: true)
          |> Enum.map(&Jason.decode!/1)

  # The frames a stream is sent without having asked, which each test holds to their schema.
  @unasked ~w(coding_targets coding_inbox_changed coding_notice coding_options_changed
              coding_usage_changed)

  defp result(reply, name) do
    assert WireSchema.errors(reply["result"], WireSchema.ref(name), @schema) == [], name
    reply
  end

  # A live frame holds to the schema named after its type and is the
  # contract's golden frame of that type, the handles minted for this run
  # aside.
  defp golden_frame(frame) do
    assert WireSchema.errors(frame, WireSchema.ref(frame["type"]), @schema) == []
    golden = Enum.find(@golden, &(&1["type"] == frame["type"]))
    handles = ~w(executor_id notice_id)
    assert Map.drop(frame, handles) == Map.drop(golden, handles)
    frame
  end

  setup ctx do
    home = SafeRm.make_tmp_dir!("companion-code")
    path = Path.join(System.tmp_dir!(), "fermix-code-#{System.unique_integer([:positive])}.sock")

    on_exit(fn ->
      SafeRm.rm(path)
      SafeRm.rm_rf!(home)
    end)

    store = CodingStore.start!(if at = ctx[:clock], do: [clock: fn -> at end], else: [])

    repo =
      start_supervised!(
        {Repo,
         name: nil,
         enabled: true,
         database_path: Path.join(home, "memory.db"),
         coding_store: store}
      )

    connections = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    registry = :"code_channel_test_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    test = self()

    scan = fn source, _, _ ->
      send(test, {:scan, source.vendor})
      send(test, {:observed, source})
      {:ok, %{changed: 0, cursor: nil}}
    end

    index =
      start_supervised!(
        {Index,
         name: nil,
         store: store,
         registry: registry,
         watch: fn _ -> {:ok, []} end,
         enabled?: fn -> true end,
         profile_mark: fn _ -> :fixture end,
         scan: scan}
      )

    passive = fn vendor, _ -> %{vendor: vendor, ready: false, state: :unverified} end
    check = fn vendor, _ -> %{vendor: vendor, ready: true, state: :ready, account_id: "work"} end

    original = check

    check = fn vendor, opts ->
      if ctx[:slow] == true and vendor == "codex" do
        send(test, {:started, self()})

        receive do
          :finish -> :ok
        after
          10_000 -> raise "missing release"
        end
      end

      original.(vendor, opts)
    end

    coding = [
      repo: repo,
      index: index,
      registry: registry,
      active: registry,
      passive: passive,
      check: check,
      profile_mark: fn _ -> :fixture end,
      computer_name: "Studio Mac",
      always_on?: false,
      enabled?: fn -> ctx[:off] != true end
    ]

    coding = coding ++ CodingDriver.usage() ++ Map.get(ctx, :coding, [])

    # A linked computer answers nothing, at once or when the test lets it. A
    # Continue is told apart, and the test says which are acknowledged, in turn.
    turns = start_supervised!({Agent, fn -> Map.get(ctx, :acknowledges, []) end}, id: :turns)
    next = fn -> Agent.get_and_update(turns, &{List.first(&1, false), Enum.drop(&1, 1)}) end

    invoke = fn
      peer, _, _, %{"request" => %{"type" => "coding_continue"} = request}, _, _ ->
        send(test, {:continued, request})
        send(test, {:continuing, self()})
        view = %{"result" => %{"continued" => true}}

        if answers?(next.()),
          do: {:ok, %Outcome{status: :ok, computer: peer.device_id, result: view}},
          else: {:error, :not_connected}

      _, _, _, _, _, _ ->
        if ctx[:asked] do
          send(test, {:asked, self()})

          receive do
            :answer -> :ok
          after
            10_000 -> raise "the test never let the computer answer"
          end
        end

        {:error, :not_connected}
    end

    # The computers linked to this home, which a test moves as it goes.
    linked = start_supervised!({Agent, fn -> List.wrap(ctx[:linked]) end})

    coding =
      if ctx[:linked],
        do:
          Keyword.merge(coding,
            computers: fn -> {:ok, Agent.get(linked, & &1)} end,
            invoke: invoke
          ),
        else: coding

    tasks = start_supervised!({Task.Supervisor, []})

    coding =
      if ctx[:driven] || ctx[:terminal],
        do: execution(home, coding, test, ctx[:misroute]),
        else: coding

    # The live-list reads a session's Close ends reach the test instead.
    coding = if ctx[:shown], do: Keyword.put(coding, :shown, test), else: coding
    # The media store lives in the Code home, as the engine's does.
    coding =
      if ctx[:inbox], do: Keyword.put(coding, :home, Path.join(home, "private")), else: coding

    # The holder of the terminals' requests, which such a test starts under this name.
    coding =
      if ctx[:terminal],
        do:
          Keyword.put(
            coding,
            :terminal_requests,
            :"code_holder_#{System.unique_integer([:positive])}"
          ),
        else: coding

    pid = if ctx[:descendant], do: ParentProcess.os_pid(), else: String.to_integer(System.pid())

    connection = [
      task_supervisor: tasks,
      registry: registry,
      scope: ctx[:scope] || :all,
      daemon_os_pid: pid,
      request_opts: [engine_role: %{role: :primary, primary: nil}],
      primary_epoch: fn -> {:ok, 3} end,
      move_in_progress: fn -> :none end,
      coding: coding,
      inbox: if(ctx[:inbox], do: inbox(home)),
      takes_files: ctx[:takes_files] != false,
      code_device: ctx[:code_device] || {:desktop, Service.local_desktop()}
    ]

    opts = [
      name: nil,
      socket_path: path,
      connection_supervisor: connections,
      connection_opts: connection
    ]

    start_supervised!({Endpoint, opts})

    %{
      socket: socket!(path),
      endpoint: opts,
      registry: registry,
      opts: coding,
      store: store,
      home: home,
      tasks: tasks,
      connections: connections,
      linked: linked
    }
  end

  # One app's connection to the home.
  defp socket!(path) do
    {:ok, socket} =
      :gen_tcp.connect({:local, String.to_charlist(path)}, 0, [
        :binary,
        active: false,
        packet: :line,
        buffer: 131_072
      ])

    on_exit(fn -> :gen_tcp.close(socket) end)
    socket
  end

  # Another app of the owner's, on a device of its own, whose door is beside the first one's.
  defp beside(ctx, device) do
    path = Path.join(System.tmp_dir!(), "fermix-code-#{System.unique_integer([:positive])}.sock")
    on_exit(fn -> SafeRm.rm(path) end)
    connection = Keyword.put(ctx.endpoint[:connection_opts], :code_device, {:phone, device})
    opts = Keyword.merge(ctx.endpoint, socket_path: path, connection_opts: connection)
    start_supervised!({Endpoint, opts}, id: device)
    %{ctx | socket: socket!(path)}
  end

  # Whether a linked computer acknowledges a Continue, which one on `:hold` does
  # as the test lets it, and one on `:refuse` does not, as late.
  defp answers?(held) when held in [:hold, :refuse] do
    receive do
      :answer -> held == :hold
    after
      10_000 -> raise "the test never let the computer answer"
    end
  end

  defp answers?(answer) when is_boolean(answer), do: answer

  defmodule Sink do
    @moduledoc false
    @spec handle_message(map(), pid()) :: :ok
    def handle_message(%{content: text}, owner) when is_pid(owner) do
      send(owner, {:wrong_route, text})
      :ok
    end
  end

  defp execution(home, coding, test, misroute) do
    File.mkdir_p!(Path.join(home, "project/.git"))
    driver = CodingDriver.options()

    prepare = fn task, req, opts ->
      if misroute, do: route_to_test_agent(test, req)
      CodingDriver.prepare(task, req, opts)
    end

    coding
    |> Keyword.merge(Keyword.delete(driver, :registry))
    |> Keyword.merge(
      prepare: prepare,
      os_home: home,
      home: Path.join(home, "private"),
      protected: []
    )
  end

  # The owner's attachment inbox over a running media store, as chat has it.
  defp inbox(home) do
    store =
      start_supervised!(
        {MediaStore,
         name: nil, root: Path.join([home, "private", "mobile"]), max_media_bytes: 4_096},
        id: :code_media
      )

    start_supervised!({Inbox, name: nil, dir: Path.join(home, "inbox"), store: store},
      id: :code_inbox
    )
  end

  defp route_to_test_agent(owner, req) do
    msg = %Message{
      id: req["request_id"],
      channel: "companion",
      chat_id: "main",
      sender: "owner",
      content: req["text"],
      reply_target: "main"
    }

    :ok =
      Gateway.ingest([msg],
        channel: __MODULE__,
        agent: Sink,
        agent_server: owner,
        reply_fn: fn _ -> flunk("unexpected outbound response") end
      )
  end

  defp observe_routes(ctx) do
    session = :trace.session_create(__MODULE__, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)

    for {mod, fun, arity} <- [
          {Execution, :start, 2},
          {Gateway, :ingest, 2},
          {Queue, :handle_message, 2},
          {MainAgent, :checkout_turn_state, 2},
          {AgentLoop, :run, 1},
          {ProviderTelemetry, :emit_call, 3},
          {ConversationStore, :add_message, 4},
          {Repo, :insert_message, 2},
          {Repo, :append_mobile_client_message, 2},
          {Continuation, :dispatch, 4}
        ] do
      Code.ensure_loaded!(mod)
      assert :trace.function(session, {mod, fun, arity}, true, [:local]) == 1
    end

    for pid <- [ctx.tasks, ctx.opts[:repo], ctx.opts[:sessions], ctx.opts[:worker]] do
      assert :trace.process(session, pid, true, [:call, :arity, :set_on_spawn]) == 1
    end

    TelemetryCapture.attach([[:fermix, :harness, :run_start], [:fermix, :harness, :run_complete]],
      rail: "code"
    )

    session
  end

  defp trace_delivered(session) do
    ref = :trace.delivered(session, :all)
    assert_receive {:trace_delivered, :all, ^ref}, 10_000
    assert_received {:trace, _, :call, {Execution, :start, 2}}
  end

  defp invoke(ctx, scope, op, data \\ %{}) do
    request = CodingDriver.request(scope, op, data)
    :ok = :gen_tcp.send(ctx.socket, [Jason.encode!(request), "\n"])
    receive_result(ctx.socket, request["request_id"], 32)
  end

  defp receive_result(_socket, _id, 0), do: flunk("no Code receipt within 32 frames")

  defp receive_result(socket, id, left) do
    {:ok, line} = :gen_tcp.recv(socket, 0, 15_000)

    case Jason.decode!(line) do
      %{"type" => "coding_result", "request_id" => ^id, "result" => result} -> result
      %{"type" => "coding_error"} = error -> flunk(inspect(error))
      %{"type" => "coding_" <> _} -> receive_result(socket, id, left - 1)
    end
  end

  defp run_code(ctx, session) do
    %{"targets" => [target], "action_window" => window} = hello(ctx)
    [{_, connection, :worker, _}] = DynamicSupervisor.which_children(ctx.connections)
    assert :trace.process(session, connection, true, [:call, :arity, :set_on_spawn]) == 1

    scope = %{
      executor_id: target["executor_id"],
      binding_revision: target["binding_revision"],
      window: window
    }

    assert %{"continued" => true} = invoke(ctx, scope, "continue", %{"expected_rev" => 0})
    {:ok, home} = Repo.coding(:home_id, server: ctx.opts[:repo])
    {:ok, _} = Registry.register(ctx.registry, {:index, home, "main"}, :desktop)
    %{"folders" => folders} = invoke(ctx, scope, "folders")
    folder = Enum.find(folders, &(&1["name"] == "project"))

    assert %{"approved" => true} =
             invoke(ctx, scope, "grant", %{
               "folder_id" => folder["folder_id"],
               "expected_rev" => folder["revision"]
             })

    text = "Check this isolated project #{System.unique_integer([:positive])}"

    start = %{
      "text" => text,
      "intent" => "start",
      "agent" => "codex",
      "folder_id" => folder["folder_id"],
      "expected_rev" => 0
    }

    assert %{"task_id" => task, "turn_id" => turn} = invoke(ctx, scope, "turn", start)
    assert_receive {:coding_activity, _, ^task, :needs_input}, 15_000

    assert %{"pending" => [card], "revision" => rev} =
             invoke(ctx, scope, "open", %{"task_id" => task})

    answer = %{
      "task_id" => task,
      "turn_id" => turn,
      "expected_rev" => rev,
      "decision_id" => card["decision_id"],
      "digest" => card["digest"],
      "choice_id" => hd(card["choices"])["id"]
    }

    assert %{"accepted" => true} = invoke(ctx, scope, "answer", answer)
    assert_receive {:coding_activity, _, ^task, :completed}, 15_000

    assert %{"entries" => [%{"turn_id" => ^turn, "status" => "completed"}]} =
             invoke(ctx, scope, "inbox")

    assert File.read!(Path.join(ctx.home, "project/starts")) == "opened\n"

    assert %{"ref" => "link-1", "choice" => "yes"} =
             ctx.home |> Path.join("project/answers") |> File.read!() |> Jason.decode!()

    {turn, text}
  end

  @tag driven: true, misroute: true
  test "the isolation probe detects an intentional handoff to a local test agent", ctx do
    session = observe_routes(ctx)
    {_, text} = run_code(ctx, session)
    assert_receive {:wrong_route, ^text}
    trace_delivered(session)
    assert_received {:trace, _, :call, {Gateway, :ingest, 2}}
  end

  @tag driven: true
  test "a Code-only journey crosses the worker and misses every personal agent path", ctx do
    session = observe_routes(ctx)
    {turn, text} = run_code(ctx, session)
    trace = "harness_code_" <> turn

    assert_receive {:telemetry, [:fermix, :harness, :run_start], _,
                    %{session_id: ^trace} = opened}

    assert_receive {:telemetry, [:fermix, :harness, :run_complete], _,
                    %{session_id: ^trace} = ended}

    refute inspect([opened, ended]) =~ text

    selector = %{
      agent_id: "main",
      kind: "chat_message",
      channel: "companion",
      chat_id: "main",
      thread_scope: "root"
    }

    assert {:ok, 0} = Repo.message_count(selector, server: ctx.opts[:repo])
    assert Registry.lookup(ctx.registry, "main") == []
    trace_delivered(session)
    refute_received {:trace, _, :call, _}
  end

  defp send_request(ctx, event) do
    :ok = :gen_tcp.send(ctx.socket, Jason.encode!(event) <> "\n")
    frame!(ctx)
  end

  # The next frame the app is sent, a pushed one held to its schema.
  defp frame!(ctx) do
    {:ok, line} = :gen_tcp.recv(ctx.socket, 0, 10_000)
    frame = Jason.decode!(line)

    if frame["type"] in @unasked,
      do: assert(WireSchema.errors(frame, WireSchema.ref(frame["type"]), @schema) == [])

    frame
  end

  # A Continue as its app sees it: the receipt, and the computer as it now
  # stands, in whichever order the two come.
  defp continue(ctx, request) do
    :ok = :gen_tcp.send(ctx.socket, Jason.encode!(request) <> "\n")
    frames = for _ <- 1..2, do: frame!(ctx)
    assert [%{"targets" => [now | _]}] = for(%{"type" => "coding_targets"} = f <- frames, do: f)
    assert now["continued"]
    assert [reply] = for(%{"type" => "coding_result"} = f <- frames, do: f)
    result(reply, "coding_continue_result")
  end

  # A `coding_changed` as the app decodes it, held to the shape the apps
  # vendor.
  defp changed!(line) do
    frame = Jason.decode!(line)
    assert WireSchema.errors(frame, WireSchema.ref("coding_changed"), @schema) == []
    frame
  end

  defp hello(ctx, version \\ 8),
    do:
      send_request(ctx, %{
        type: "client_hello",
        scope: "code",
        coding_v: 2,
        protocol_version: version
      })

  test "an app on the home's own computer is told that Code runs on its computer", ctx do
    assert %{"targets" => [%{"this_computer" => true}]} = hello(ctx)
  end

  test "without the owner's media store the Code hello offers no files", ctx do
    assert %{"type" => "coding_hello", "targets" => [target]} = frame = hello(ctx)
    refute Map.has_key?(target, "attachments")
    assert WireSchema.errors(frame, WireSchema.ref("coding_hello"), @schema) == []
  end

  # A phone's or a linked desktop's channel: the computer runs the inbox,
  # but the app's files are elsewhere.
  @tag inbox: true, takes_files: false
  test "an app that hands the computer no files is offered none, yet its history knows the copies",
       ctx do
    assert %{"type" => "coding_hello", "targets" => [target]} = hello(ctx)
    refute Map.has_key?(target, "attachments")
    [{_, connection, _, _}] = DynamicSupervisor.which_children(ctx.connections)
    %{code: %{scope: scope}, inbox: inbox} = :sys.get_state(connection)
    refute Keyword.has_key?(scope.opts, :attachments)
    %{store: store} = :sys.get_state(inbox)
    assert Attachments.copies_dir(scope.opts) == MediaStore.copies_dir(store)
  end

  @tag driven: true, inbox: true
  test "files a turn cannot take are answered with a sentence and the stream stays open", ctx do
    assert %{"targets" => [target], "action_window" => window} = hello(ctx)
    assert target["attachments"] == %{"max_files" => 8, "max_bytes" => 4_096}

    scope = %{
      executor_id: target["executor_id"],
      binding_revision: target["binding_revision"],
      window: window
    }

    assert %{"continued" => true} = invoke(ctx, scope, "continue", %{"expected_rev" => 0})
    %{"folders" => folders} = invoke(ctx, scope, "folders")
    folder = Enum.find(folders, &(&1["name"] == "project"))
    grant = %{"folder_id" => folder["folder_id"], "expected_rev" => folder["revision"]}
    assert %{"approved" => true} = invoke(ctx, scope, "grant", grant)

    start = %{
      "text" => "Match this screenshot.",
      "intent" => "start",
      "agent" => "codex",
      "folder_id" => folder["folder_id"],
      "expected_rev" => 0,
      "attach_ids" => ["shot_01"]
    }

    assert %{"code" => "attachment_missing", "message" => missing} =
             refusal(ctx, scope, "turn", start)

    assert missing == "Fermix no longer has a file this message names. Attach it again."

    assert %{"entries" => []} = invoke(ctx, scope, "inbox")
    refute File.exists?(Path.join(ctx.home, "project/starts"))
  end

  # The computer's own frames, such as a grant's `coding_targets`, can come
  # before the refusal.
  defp refusal(ctx, scope, op, data) do
    request = CodingDriver.request(scope, op, data)
    :ok = :gen_tcp.send(ctx.socket, [Jason.encode!(request), "\n"])
    id = request["request_id"]

    Enum.find_value(1..8, fn _ ->
      case frame!(ctx) do
        %{"type" => "coding_error", "request_id" => ^id} = error -> error
        %{"type" => type} when type != "coding_result" -> nil
      end
    end)
  end

  test "a current desktop can discover Code over its owner hello without opening a source", ctx do
    msg = %{
      type: "client_hello",
      protocol_version: 8,
      caps: %{coding: %{version: 2, notices_v: 1}}
    }

    assert %{
             "type" => "server_hello",
             "caps" => %{"coding" => %{"version" => 2, "notices_v" => 1}}
           } = send_request(ctx, msg)

    refute_received {:scan, _}
  end

  for {said, more, taken} <- [
        {"it can start a session of any harness", %{agents_v: 1}, %{"agents_v" => 1}},
        {"nothing of the harnesses it can start", %{}, %{}},
        {"it in words this home does not read", %{agents_v: 2}, %{}},
        {"it draws what is left of a plan", %{usage_v: 1}, %{"usage_v" => 1}},
        {"that in words this home does not read", %{usage_v: 2}, %{}},
        {"it draws fast mode", %{fast_v: 1}, %{"fast_v" => 1}},
        {"that in another version", %{fast_v: 2}, %{}},
        {"it can have a session compressed", %{compact_v: 1}, %{"compact_v" => 1}},
        {"that as no number", %{compact_v: true}, %{}},
        {"it offers commands and skills", %{commands_v: 1}, %{"commands_v" => 1}},
        {"that in a later version", %{commands_v: 2}, %{}},
        {"it can say why with a no", %{reason_v: 1}, %{"reason_v" => 1}},
        {"it can stop what one step left running", %{stop_step_v: 1}, %{"stop_step_v" => 1}},
        {"it shows a session's further folders", %{folders_v: 1}, %{"folders_v" => 1}},
        {"it can go back to an earlier message", %{rewind_v: 1}, %{"rewind_v" => 1}},
        {"it can give a session a goal", %{goal_v: 1}, %{"goal_v" => 1}},
        {"it shows a run's session that waits for a yes", %{runs_v: 1}, %{"runs_v" => 1}}
      ] do
    test "an app that says #{said} is told what was taken of it", ctx do
      caps = %{coding: Map.merge(%{version: 2}, unquote(Macro.escape(more)))}
      ack = send_request(ctx, %{type: "client_hello", protocol_version: 8, caps: caps})
      assert ack["caps"]["coding"] == Map.put(unquote(Macro.escape(taken)), "version", 2)
    end
  end

  for {said, things} <- [
        {%{usage_v: 1}, [:usage]},
        {%{fast_v: 1}, [:fast]},
        {%{compact_v: 1}, [:compact]},
        {%{commands_v: 1}, [:commands]},
        {%{reason_v: 1}, [:reason]},
        {%{stop_step_v: 1}, [:stop_step]},
        {%{folders_v: 1}, [:folders]},
        {%{rewind_v: 1}, [:rewind]},
        {%{goal_v: 1}, [:goal]},
        {%{runs_v: 1}, [:runs]},
        {%{usage_v: 1, fast_v: 1, compact_v: 1}, [:usage, :fast, :compact]},
        {%{fast_v: 2, compact_v: 2}, []}
      ] do
    test "a Code stream of an app that says #{inspect(said)} draws #{inspect(things)}", ctx do
      %{scope: scope} = continued(ctx, unquote(Macro.escape(said)))
      every = [:usage, :fast, :compact, :commands, :reason, :stop_step, :folders, :rewind]
      every = every ++ [:goal, :runs]
      assert Enum.filter(every, &AppWords.draws?(scope, &1)) == unquote(things)
    end
  end

  # A computer that has a third harness, and a home whose owner chose it.
  @third [harnesses: [Harness.Codex, Harness.Claude, PaperHarness], default_agent: "paper"]
  for {said, more, names, default} <- [
        {"can start a session of any harness", %{agents_v: 1}, ~w(codex claude paper), "paper"},
        {"says nothing of the harnesses it can start", %{}, ~w(codex claude), nil}
      ] do
    @tag coding: @third
    test "a Code stream of an app that #{said} names #{length(names)}", ctx do
      hello = %{type: "client_hello", scope: "code", protocol_version: 8, coding_v: 2}
      hello = Map.merge(hello, unquote(Macro.escape(more)))
      assert %{"targets" => [%{"agents" => agents}]} = said = send_request(ctx, hello)
      assert WireSchema.errors(said, WireSchema.ref("coding_hello"), @schema) == []
      assert Enum.map(agents, & &1["vendor"]) == unquote(names)
      assert said["default_agent"] == unquote(default)
    end
  end

  for {flag, payload} <- [
        {:ordinary, %{protocol_version: 8}},
        {:older, %{protocol_version: 7, caps: %{coding: %{version: 2}}}},
        {:off, %{protocol_version: 8, caps: %{coding: %{version: 2}}}},
        {:unknown, %{protocol_version: 8, caps: %{coding: %{version: 9}}}}
      ] do
    @tag off: flag == :off
    test "desktop #{flag} chat hello has no unnegotiated Code capability", ctx do
      msg = Map.put(unquote(Macro.escape(payload)), :type, "client_hello")
      assert %{"type" => "server_hello"} = ack = send_request(ctx, msg)
      refute get_in(ack, ["caps", "coding"])
      refute_received {:scan, _}
    end
  end

  @tag off: true
  test "an owner cannot bypass the global operator switch through a direct Code stream", ctx do
    assert %{"type" => "error"} = hello(ctx)
    refute_received {:scan, _}
  end

  test "a Code stream does not dictate, and closes on it as on any event not its own", ctx do
    assert %{"targets" => _targets} = hello(ctx, 9)
    [{connection, _}] = Registry.lookup(ctx.registry, {:code, "main"})
    start = %{type: "dictation_start", dictation_id: "d1"}
    assert %{"type" => "coding_error"} = send_request(ctx, start)
    assert {:error, :closed} = :gen_tcp.recv(ctx.socket, 0, 10_000)
    ref = Process.monitor(connection)
    assert_receive {:DOWN, ^ref, :process, ^connection, _reason}, 10_000
  end

  test "a Code subscriber has a bounded outbound queue and a safe remediation message", ctx do
    %{"targets" => [target]} = hello(ctx)
    [{connection, _}] = Registry.lookup(ctx.registry, {:code, "main"})
    socket = :sys.get_state(connection).socket

    assert {:ok, [high_watermark: 4_194_304, low_watermark: 131_072]} =
             :inet.getopts(socket, [:high_watermark, :low_watermark])

    req = %{
      type: "coding_list",
      coding_v: 2,
      request_id: "restricted",
      executor_id: target["executor_id"],
      binding_revision: target["binding_revision"]
    }

    assert %{"code" => "continue_required", "message" => why} = send_request(ctx, req)
    assert why =~ "Continue"
    refute why =~ ctx.home
  end

  test "a late open never reattaches a closed reader or bypasses the eight-follow bound", ctx do
    %{"targets" => [target], "action_window" => window} = hello(ctx)
    host = target["executor_id"]

    req = %{
      type: "coding_continue",
      request_id: "go",
      action_window: window,
      expected_rev: 0,
      coding_v: 2,
      executor_id: host,
      binding_revision: target["binding_revision"]
    }

    continue(ctx, req)
    [{connection, _}] = Registry.lookup(ctx.registry, {:code, "main"})
    slow = make_ref()
    # Deliver the task result ourselves after the close, in the opposite
    # order from the requests. No race against a worker or a timer.
    :sys.replace_state(connection, fn state ->
      opened = Map.new(1..7, &{{host, "t#{&1}"}, target["binding_revision"]})

      pending = %{
        "type" => "coding_open",
        "request_id" => "pending",
        "executor_id" => host,
        "task_id" => "t8"
      }

      state |> put_in([:code, :opened], opened) |> put_in([:code, :pending, slow], pending)
    end)

    base = Map.take(req, [:coding_v, :executor_id, :binding_revision])
    open = Map.merge(base, %{type: "coding_open", task_id: "t9", request_id: "extra"})
    assert %{"code" => "too_many_followed"} = send_request(ctx, open)
    close = Map.merge(base, %{type: "coding_close", task_id: "t8", request_id: "close"})
    assert %{"type" => "coding_result"} = send_request(ctx, close)
    send(connection, {slow, {:ok, %{task_id: "t8", title: "private"}}})
    assert {:ok, line} = :gen_tcp.recv(ctx.socket, 0, 10_000)
    assert %{"request_id" => "pending", "code" => "detached"} = Jason.decode!(line)
    refute line =~ "private"
    refute Map.has_key?(:sys.get_state(connection).code.opened, {host, "t8"})
  end

  @tag shown: true
  test "a dropped connection closes every session it had open", ctx do
    %{"targets" => [target], "action_window" => window} = hello(ctx)
    host = target["executor_id"]
    binding = target["binding_revision"]

    req = %{
      type: "coding_continue",
      request_id: "go",
      action_window: window,
      expected_rev: 0,
      coding_v: 2,
      executor_id: host,
      binding_revision: binding
    }

    continue(ctx, req)
    [{connection, _}] = Registry.lookup(ctx.registry, {:code, "main"})
    opened = make_ref()

    # The open's answer is delivered by hand: no session row is needed.
    :sys.replace_state(connection, fn state ->
      pending = %{
        "type" => "coding_open",
        "request_id" => "open",
        "executor_id" => host,
        "task_id" => "t1",
        "binding_revision" => binding
      }

      put_in(state, [:code, :pending, opened], pending)
    end)

    send(connection, {opened, {:ok, %{task_id: "t1"}}})
    assert {:ok, line} = :gen_tcp.recv(ctx.socket, 0, 10_000)
    assert %{"request_id" => "open", "type" => "coding_result"} = Jason.decode!(line)

    ref = Process.monitor(connection)
    :ok = :gen_tcp.close(ctx.socket)
    assert_receive {:DOWN, ^ref, :process, ^connection, _}, 10_000
    assert_receive {:"$gen_cast", {:close, {_, _, "t1"}}}, 10_000
  end

  test "a session's tail is this connection's: only its own position and end reach the app",
       ctx do
    %{"targets" => [target], "action_window" => window} = hello(ctx)
    host = target["executor_id"]
    binding = target["binding_revision"]

    req = %{
      type: "coding_continue",
      request_id: "go",
      action_window: window,
      expected_rev: 0,
      coding_v: 2,
      executor_id: host,
      binding_revision: binding
    }

    continue(ctx, req)
    [{connection, _}] = Registry.lookup(ctx.registry, {:code, "main"})
    opened = make_ref()

    :sys.replace_state(connection, fn state ->
      pending = %{
        "type" => "coding_open",
        "request_id" => "open",
        "executor_id" => host,
        "task_id" => "t1",
        "binding_revision" => binding
      }

      put_in(state, [:code, :pending, opened], pending)
    end)

    send(connection, {opened, {:ok, %{task_id: "t1"}}})
    assert {:ok, line} = :gen_tcp.recv(ctx.socket, 0, 10_000)
    assert %{"request_id" => "open", "type" => "coding_result"} = Jason.decode!(line)
    own = :sys.get_state(connection).code.scope.stream

    # Another connection's tail on the same session, then this one's: only
    # this one's reaches the socket, in order.
    send(connection, {:coding_tail, host, "t1", "another-connection", 5})
    send(connection, {:coding_tail, host, "t1", "another-connection", :ended})
    send(connection, {:coding_tail, host, "t1", own, 6})
    assert {:ok, line} = :gen_tcp.recv(ctx.socket, 0, 10_000)

    assert %{"type" => "coding_changed", "task_id" => "t1", "status" => "progress", "seq" => 6} =
             changed!(line)

    send(connection, {:coding_tail, host, "t1", own, :ended})
    assert {:ok, line} = :gen_tcp.recv(ctx.socket, 0, 10_000)

    assert %{"type" => "coding_changed", "task_id" => "t1", "status" => "tail_ended"} =
             changed!(line)
  end

  test "a turn's status reaches the app in the contract's words, a stopped turn as stopped",
       ctx do
    %{"targets" => [target], "action_window" => window} = hello(ctx)
    host = target["executor_id"]

    req = %{
      type: "coding_continue",
      request_id: "go",
      action_window: window,
      expected_rev: 0,
      coding_v: 2,
      executor_id: host,
      binding_revision: target["binding_revision"]
    }

    continue(ctx, req)
    [{connection, _}] = Registry.lookup(ctx.registry, {:code, "main"})

    # The owner on this computer announces an atom; a linked computer's
    # relay arrives as the string it carried home.
    for {status, said} <-
          [
            running: "running",
            interrupted: "stopped",
            completed: "completed",
            unknown: "unknown"
          ] ++ [{"interrupted", "stopped"}, {"needs_input", "needs_input"}] do
      send(connection, {:coding_activity, host, "t1", status})
      assert {:ok, line} = :gen_tcp.recv(ctx.socket, 0, 10_000)
      assert %{"type" => "coding_changed", "task_id" => "t1", "status" => ^said} = changed!(line)
    end
  end

  # An app that follows its list, and a session of the owner's terminal in it.
  defp terminals(ctx) do
    %{"action_window" => window, "targets" => [target]} = hello(ctx)
    [{connection, _}] = Registry.lookup(ctx.registry, {:code, "main"})
    binding = target["binding_revision"]
    base = %{coding_v: 2, executor_id: target["executor_id"], binding_revision: binding}
    grant = Map.merge(base, %{request_id: "go", expected_rev: 0, action_window: window})
    continue(ctx, Map.put(grant, :type, "coding_continue"))
    name = ctx.opts[:terminal_requests]
    session = TerminalSession.reached!(:sys.get_state(connection).code.scope, name: name)
    list = Map.merge(base, %{type: "coding_list", request_id: "list"})
    assert %{"result" => %{"rows" => [row]}} = send_request(ctx, list)
    session = Map.merge(session, %{base: base, window: window, connection: connection})
    {Map.merge(ctx, session), row["revision"]}
  end

  # What the change of a card brings the app: that it changed, then the session's row.
  defp told(ctx, revision) do
    task = ctx.task_id
    assert {:ok, line} = :gen_tcp.recv(ctx.socket, 0, 10_000)
    assert %{"task_id" => ^task} = said = changed!(line)
    rows = frame!(ctx)
    assert WireSchema.errors(rows, WireSchema.ref("coding_rows"), @schema) == []
    assert %{"type" => "coding_rows", "rows" => [%{"task_id" => ^task} = row]} = rows
    assert row["revision"] > revision
    {Map.drop(said, ~w(type coding_v executor_id task_id)), row}
  end

  # Of an unanswered card the last is what Claude Code was told, if anything.
  defp ended(ctx, id, :unanswered, given) do
    ending = %{outcome: :unanswered, by: nil, reason: nil, given: given}
    TerminalRequests.ended(ctx.holder, id, ending)
  end

  defp ended(ctx, id, outcome, by),
    do: TerminalRequests.ended(ctx.holder, id, %{outcome: outcome, by: by, reason: nil})

  @tag :terminal
  test "each change of a card of the owner's terminal is told once, its row after it", ctx do
    {ctx, first} = terminals(ctx)
    pears = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    assert {%{"status" => "needs_input"} = said, row} = told(ctx, first)
    assert map_size(said) == 1
    assert %{"activity" => "needs_answer", "active_turn_id" => turn} = row
    plums = TerminalSession.ask!(ctx, "call-plums", %{"command" => "wc -l plums.txt"})

    assert {%{"status" => "needs_input"}, %{"active_turn_id" => ^turn} = row} =
             told(ctx, row["revision"])

    # Taken, then not confirmed: one card waits still.
    assert {:ok, card} = TerminalRequests.question(ctx.holder, ctx.s, ctx.task_id, pears)
    card = card |> Jason.encode!() |> Jason.decode!()
    given = Map.put(answer(ctx, card), :expected_rev, row["revision"])
    put(ctx, "coding_answer", "answer", given)
    assert_receive {:terminal_request, ^pears, {:answer, %{kind: :allow_once}}}, 10_000
    assert {said, %{"activity" => "needs_answer"} = row} = told(ctx, row["revision"])
    assert said == %{"status" => "needs_input"}
    :ok = TerminalRequests.unconfirmed(ctx.holder, pears)
    # The app's own reply has its own place between the two.
    {:ok, one} = :gen_tcp.recv(ctx.socket, 0, 10_000)
    {:ok, two} = :gen_tcp.recv(ctx.socket, 0, 10_000)
    {:ok, three} = :gen_tcp.recv(ctx.socket, 0, 10_000)
    frames = Enum.map([one, two, three], &Jason.decode!/1)
    assert [%{"code" => "outcome_unknown", "message" => message}] = of(frames, "coding_error")
    assert message == "Claude Code has not confirmed your answer yet. Look in the terminal."
    assert [%{"status" => "needs_input"} = said] = of(frames, "coding_changed")
    refute Map.has_key?(said, "decision_id")

    assert [%{"rows" => [%{"activity" => "needs_answer", "revision" => moved}]}] =
             of(frames, "coding_rows")

    assert moved > row["revision"]

    # Each ending names its card, what came of it and who decided.
    :ok = ended(ctx, plums, :denied, :terminal)
    assert {said, row} = told(ctx, moved)

    assert said == %{
             "status" => "resolved",
             "decision_id" => plums,
             "outcome" => "denied",
             "by" => "terminal"
           }

    assert %{"activity" => "open_elsewhere", "active_turn_id" => nil} = row
    :ok = ended(ctx, pears, :allowed, :app)
    assert {said, _row} = told(ctx, row["revision"])

    assert said == %{
             "status" => "resolved",
             "decision_id" => pears,
             "outcome" => "allowed",
             "by" => "app"
           }
  end

  @tag :terminal
  test "a card that ends says whether another still waits, and none decided for nobody", ctx do
    {ctx, first} = terminals(ctx)
    pears = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    {_said, row} = told(ctx, first)
    _plums = TerminalSession.ask!(ctx, "call-plums", %{"command" => "wc -l plums.txt"})
    {_said, row} = told(ctx, row["revision"])
    :ok = ended(ctx, pears, :unanswered, nil)
    assert {said, %{"activity" => "needs_answer"}} = told(ctx, row["revision"])
    assert said == %{"status" => "needs_input", "decision_id" => pears, "outcome" => "unanswered"}
  end

  @tag :terminal
  test "an app that may not read this computer hears of no card", ctx do
    {ctx, first} = terminals(ctx)
    :sys.replace_state(ctx.connection, &%{&1 | move_in_progress: fn -> :moving end})
    pears = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    _ = :sys.get_state(ctx.connection)
    :sys.replace_state(ctx.connection, &%{&1 | move_in_progress: fn -> :none end})
    :ok = ended(ctx, pears, :unanswered, nil)
    # The first it is told of the card is its end, once it may read there again.
    assert {%{"status" => "resolved", "decision_id" => ^pears}, _row} = told(ctx, first)
  end

  # Every frame of the example the apps build from, in its order, played by the engine: two
  # requests wait in a terminal, an answer is taken, and another is not confirmed at once.
  # Then a question is answered, a plan approved, and a rule looked at and saved. Its
  # computer has the first two harnesses.
  @tag :terminal
  @tag coding: [harnesses: [Harness.Codex, Harness.Claude]]
  test "the example exchange of a terminal's requests is the engine's own", ctx do
    {ctx, _first} = terminals(ctx)
    :sys.replace_state(ctx.connection, &put_in(&1.code.scope, ctx.s))
    typed = TerminalSession.prompt(ctx, TerminalSession.prompt_id(), "Count the pears")
    typed = Map.put(Jason.decode!(typed), "permissionMode", "default")
    File.write!(ctx.path, Jason.encode!(typed) <> "\n")

    asked = %{"command" => "wc -l pears.txt", "description" => "Count the pears"}
    pears = TerminalSession.ask!(ctx, "count-pears", asked)
    came = sent(ctx, 2)
    [_, opened] = open = exchanged(ctx, "coding_open", "open")
    page = %{"url" => "https://pears.example/prices", "prompt" => "What does a crate cost?"}
    prices = TerminalSession.ask!(ctx, "fetch-prices", "WebFetch", page)
    both = sent(ctx, 2) ++ exchanged(ctx, "coding_live", "both", %{after_seq: 0})
    [one, two] = List.last(both)["result"]["pending"]
    given = &Map.put(answer(ctx, &1), :expected_rev, opened["result"]["revision"])

    {%{kind: :allow_once}, taken} = taken(ctx, pears, "yes", given.(one))

    unsure = [put(ctx, "coding_answer", "slow", given.(two))]
    assert_receive {:terminal_request, ^prices, {:answer, %{kind: :allow_once}}}, 10_000
    unsure = unsure ++ sent(ctx, 2)
    :ok = TerminalRequests.unconfirmed(ctx.holder, prices)
    unsure = unsure ++ sent(ctx, 3) ++ exchanged(ctx, "coding_live", "waits", %{after_seq: 0})
    again = exchanged(ctx, "coding_answer", "again", given.(two))
    :ok = ended(ctx, prices, :allowed, :app)
    over = sent(ctx, 2) ++ exchanged(ctx, "coding_live", "over", %{after_seq: 0})

    rest = question(ctx) ++ plan(ctx) ++ rule(ctx, opened["result"]["revision"])
    played = List.flatten([came, open, both, taken, unsure, again, over, rest])
    example = Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_terminal.jsonl")
    example = example |> File.stream!() |> Enum.map(&Jason.decode!/1)
    assert renamed(played) == renamed(example)
  end

  # A question of two parts, the second with several choices, answered by their options.
  defp question(ctx) do
    rows = [{"North", "The rows by the barn"}, {"South", "The rows by the road"}]
    rows = part("Which rows do I count first?", "Rows", rows, false)
    crates = [{"Full", "Packed to the top"}, {"Half full", "Still being packed"}]
    crates = part("Which crates do I count?", "Crates", crates, true)

    asked = %{"questions" => [rows, crates]}
    {id, card, came} = asked(ctx, "ask-rows", "AskUserQuestion", asked, "question")
    assert [%{"options" => [_, south]} = one, %{"options" => [full, half]} = two] = card["fields"]

    answers = [
      %{field_id: one["field_id"], value: south["id"]},
      %{field_id: two["field_id"], value: [full["id"], half["id"]]}
    ]

    fields = Map.merge(answer(ctx, card), %{expected_rev: revision(came), answers: answers})
    {given, taken} = taken(ctx, id, "chosen", fields)

    assert %{kind: :submit, answers: answers} = given

    assert answers == %{
             "Which rows do I count first?" => "South",
             "Which crates do I count?" => ["Full", "Half full"]
           }

    came ++ taken
  end

  defp part(question, header, options, multiple?) do
    options = for {label, told} <- options, do: %{"label" => label, "description" => told}
    asked = %{"question" => question, "header" => header, "options" => options}
    Map.put(asked, "multiSelect", multiple?)
  end

  defp plan(ctx) do
    plan = %{
      "plan" => "# Count the pears\n\n1. Count the south rows.\n2. Add up the full crates."
    }

    {id, card, came} = asked(ctx, "plan-count", "ExitPlanMode", plan, "plan")
    fields = Map.put(answer(ctx, card), :expected_rev, revision(came))
    {%{kind: :allow_once}, taken} = taken(ctx, id, "approved", fields)
    came ++ taken
  end

  # The terminal's own steps can move the row between the look at a rule and its answer.
  defp rule(ctx, looked_at) do
    where = %{"behavior" => "allow", "destination" => "localSettings"}
    rules = [%{"toolName" => "Bash", "ruleContent" => "wc:*"}]
    ctx = Map.put(ctx, :suggested, [Map.merge(%{"type" => "addRules", "rules" => rules}, where)])
    asked = %{"command" => "wc -l crates.txt", "description" => "Count the crates"}
    {id, card, came} = asked(ctx, "count-crates", "Bash", asked, "rule")
    save = Enum.find(card["choices"], &(&1["kind"] == "save_rule"))
    assert save["requires_confirmation"]
    fields = Map.merge(answer(ctx, card), %{expected_rev: looked_at, choice_id: save["id"]})
    [_, %{"result" => shown}] = look = exchanged(ctx, "coding_rule_preview", "look", fields)
    assert %{"rule" => %{"match" => "Bash(wc:*)"}, "confirmation_id" => proof} = shown

    refute looked_at == revision(came)
    fields = Map.merge(fields, %{expected_rev: revision(came), confirmation_id: proof})
    {%{kind: :save_rule}, taken} = taken(ctx, id, "saved", fields)
    came ++ look ++ taken
  end

  # A request comes, and an app that shows the session reads its card.
  defp asked(ctx, name, tool, input, request) do
    id = TerminalSession.ask!(ctx, name, tool, input)
    came = sent(ctx, 2) ++ exchanged(ctx, "coding_live", request, %{after_seq: 0})
    assert %{"result" => %{"pending" => [%{"decision_id" => ^id} = card]}} = List.last(came)
    {id, card, came}
  end

  defp revision(frames) do
    [%{"rows" => [row]}] = of(frames, "coding_rows")
    row["revision"]
  end

  # An app's answer, what the process that asked is given of it, and how the card ends.
  defp taken(ctx, id, request, fields) do
    put = put(ctx, "coding_answer", request, fields)
    assert_receive {:terminal_request, ^id, {:answer, given}}, 10_000
    claimed = sent(ctx, 2)
    :ok = ended(ctx, id, :allowed, :app)
    {given, [put] ++ claimed ++ sent(ctx, 3)}
  end

  defp put(ctx, type, id, fields) do
    named = %{type: type, request_id: id, task_id: ctx.task_id}
    request = ctx.base |> Map.merge(named) |> Map.merge(fields)
    :ok = send_line(ctx, request)
    request |> Jason.encode!() |> Jason.decode!()
  end

  defp exchanged(ctx, type, id, fields \\ %{}), do: [put(ctx, type, id, fields), frame!(ctx)]

  # An app's reply can come before, between or after the two frames of a change.
  defp sent(ctx, n) do
    order = ~w(coding_changed coding_rows coding_result coding_error)
    frames = for _ <- 1..n, do: frame!(ctx)
    Enum.sort_by(frames, fn frame -> Enum.find_index(order, &(&1 == frame["type"])) end)
  end

  defp answer(ctx, card) do
    %{
      action_window: ctx.window,
      turn_id: card["turn_id"],
      decision_id: card["decision_id"],
      digest: card["digest"],
      choice_id: hd(card["choices"])["id"]
    }
  end

  @handles ~w(action_window active_turn_id change_cursor choice_id confirmation_id decision_id
              digest executor_id field_id folder_id folder_name from_cursor id project_id task_id
              turn_id)
  @clocks ~w(answered_at ended_at last_activity observed_at started_at updated_at)

  # Two exchanges that say the same, by where each handle recurs and not by its name, and
  # by which times are there and not by what they are.
  defp renamed(frames) do
    {frames, _names} = Enum.map_reduce(frames, %{}, &renamed/2)
    frames
  end

  defp renamed(map, names) when is_map(map) do
    {pairs, names} =
      map
      |> Enum.sort()
      |> Enum.map_reduce(names, fn {key, value}, names -> renamed(key, value, names) end)

    {Map.new(pairs), names}
  end

  defp renamed(list, names) when is_list(list), do: Enum.map_reduce(list, names, &renamed/2)

  # An answer names the options it takes by their handles.
  defp renamed(value, names) when is_map_key(names, value), do: {{:handle, names[value]}, names}
  defp renamed(value, names), do: {value, names}

  defp renamed(key, value, names) when key in @handles and is_binary(value) do
    names = Map.put_new(names, value, map_size(names))
    {{key, {:handle, names[value]}}, names}
  end

  defp renamed(key, at, names) when key in @clocks and is_integer(at), do: {{key, :at}, names}

  defp renamed(key, value, names) do
    {value, names} = renamed(value, names)
    {{key, value}, names}
  end

  defp of(frames, type), do: Enum.filter(frames, &(&1["type"] == type))

  # Requests are read in order and run side by side, so a question can pass
  # the request it is about before that one is written down.
  test "a question cannot make void a request this stream still owes the reply of", ctx do
    %{"targets" => [target], "action_window" => window} = hello(ctx)

    base = %{
      type: "coding_continue",
      request_id: "go",
      action_window: window,
      expected_rev: 0,
      coding_v: 2,
      executor_id: target["executor_id"],
      binding_revision: target["binding_revision"]
    }

    continue(ctx, base)
    [{connection, _}] = Registry.lookup(ctx.registry, {:code, "main"})
    test = self()

    held = fn ->
      if Process.put(:held, true) == nil do
        send(test, {:held, self()})
        assert_receive :go, 10_000
      end

      true
    end

    open = :sys.get_state(connection).code.scope
    late = %{open | opts: Keyword.put(open.opts, :enabled?, held)}
    :sys.replace_state(connection, &put_in(&1.code.scope, late))
    pick = Map.merge(base, %{type: "coding_default", request_id: "pick", clear: false})
    :ok = :gen_tcp.send(ctx.socket, Jason.encode!(pick) <> "\n")
    assert_receive {:held, request}, 10_000
    :sys.replace_state(connection, &put_in(&1.code.scope, open))

    ask = base |> Map.drop([:action_window, :expected_rev]) |> Map.put(:type, "coding_status")
    ask = Map.merge(ask, %{request_id: "ask", original_request_id: "pick"})
    assert %{"request_id" => "ask", "code" => "outcome_unknown"} = send_request(ctx, ask)
    send(request, :go)
    assert %{"type" => "coding_result", "request_id" => "pick"} = frame!(ctx)

    # The home owes this one nothing, so it never arrived.
    ask = %{ask | original_request_id: "lost"}
    assert %{"request_id" => "ask", "code" => "never_started"} = send_request(ctx, ask)
  end

  # The engine answered a menu from what it kept, then read the CLI again and
  # found another: the app that shows it is told, asked or not.
  test "choices that changed behind an answer reach the app, but not while the engine moves",
       ctx do
    %{"targets" => [target], "action_window" => window} = hello(ctx)
    host = target["executor_id"]

    req = %{
      type: "coding_continue",
      request_id: "go",
      action_window: window,
      expected_rev: 0,
      coding_v: 2,
      executor_id: host,
      binding_revision: target["binding_revision"]
    }

    continue(ctx, req)
    [{connection, _}] = Registry.lookup(ctx.registry, {:code, "main"})
    {:ok, scope} = Map.fetch(:sys.get_state(connection).code, :scope)
    changed = {:coding_options, host, "codex", "folder_01"}
    :ok = Activity.announce(scope, changed)
    assert %{"executor_id" => ^host} = golden_frame(frame!(ctx))

    settled = :sys.replace_state(connection, &%{&1 | move_in_progress: fn -> :moving end})
    assert settled.move_in_progress.() == :moving
    :ok = Activity.announce(scope, changed)
    :sys.replace_state(connection, &%{&1 | move_in_progress: fn -> :none end})
    :ok = Activity.announce(scope, {:coding_options, host, "claude", "folder_02"})
    assert %{"agent" => "claude", "folder_id" => "folder_02"} = frame!(ctx)
  end

  # What is held changed: the app that draws it gets the numbers, which change no choice. The
  # other, on the same home and with the same folder open, is sent nothing for it.
  test "what is left of a plan goes to the stream that draws it, and the other is sent nothing",
       ctx do
    draws = continued(ctx, %{usage_v: 1})
    plain = ctx |> beside("orchard-phone") |> continued(%{})
    other = ctx |> beside("meadow-phone") |> continued(%{usage_v: 2})
    %{executor_id: host, scope: scope, connection: connection} = draws
    told = &Activity.announce(scope, {:coding_usage, host, "claude", &1})

    :ok = told.(left(22))
    assert %{"executor_id" => ^host} = golden_frame(frame!(draws))

    # No longer held, as of an account that is no longer signed in.
    :ok = told.(nil)
    gone = frame!(draws)
    assert gone["type"] == "coding_usage_changed" and not is_map_key(gone, "usage")
    assert gone["agent"] == "claude" and gone["executor_id"] == host

    settled = :sys.replace_state(connection, &%{&1 | move_in_progress: fn -> :moving end})
    assert settled.move_in_progress.() == :moving
    :ok = told.(left(23))
    :sys.replace_state(connection, &%{&1 | move_in_progress: fn -> :none end})
    :ok = Activity.announce(scope, {:coding_usage, "elsewhere", "claude", left(24)})

    # The next thing each is told is what every app is.
    :ok = Activity.announce(scope, {:coding_options, host, "claude", "folder_01"})

    for app <- [draws, plain, other],
        do: assert(%{"type" => "coding_options_changed"} = frame!(app))
  end

  # The list an app holds is another now. One that shows none of it is sent nothing for it.
  test "a list of commands that changed is said to the stream that offers them, and to no other",
       ctx do
    draws = continued(ctx, %{commands_v: 1})
    plain = ctx |> beside("orchard-phone") |> continued(%{})
    %{executor_id: host, scope: scope} = draws
    said = &Activity.announce(scope, {:coding_commands, &1, "codex", "folder_01"})
    :ok = said.(host)
    assert %{"executor_id" => ^host} = golden_frame(frame!(draws))

    # The next thing each is told is what every app is.
    :ok = said.("elsewhere")
    :ok = Activity.announce(scope, {:coding_options, host, "codex", "folder_01"})

    for app <- [draws, plain],
        do: assert(%{"type" => "coding_options_changed"} = frame!(app))
  end

  # What is left as an app is told of it: the contract's golden where that share is 22.
  defp left(used) do
    %{
      state: "read",
      read_at: 1_797_400_000,
      limits: [
        %{length: "5 hours", used: used, mark: "ok", opens_at: 1_797_412_000},
        %{length: "Week", used: 81, mark: "close", opens_at: 1_797_800_000, model: "Meadow"},
        %{length: "Week", used: 100, mark: "used_up", model: "Fern"}
      ]
    }
  end

  # An app whose owner continued with this computer, and the connection it has.
  defp continued(ctx, more) do
    before = Registry.lookup(ctx.registry, {:code, "main"})
    said = %{type: "client_hello", scope: "code", coding_v: 2, protocol_version: 8}
    %{"targets" => [target], "action_window" => window} = send_request(ctx, Map.merge(said, more))
    [{connection, _}] = Registry.lookup(ctx.registry, {:code, "main"}) -- before

    continue(ctx, %{
      type: "coding_continue",
      request_id: "go",
      action_window: window,
      expected_rev: 0,
      coding_v: 2,
      executor_id: target["executor_id"],
      binding_revision: target["binding_revision"]
    })

    Map.merge(ctx, %{
      connection: connection,
      executor_id: target["executor_id"],
      scope: :sys.get_state(connection).code.scope
    })
  end

  test "negotiated alerts reach a desktop socket and one presentation does not drain the inbox",
       ctx do
    hello =
      send_request(ctx, %{
        type: "client_hello",
        scope: "code",
        protocol_version: 8,
        coding_v: 2,
        notices_v: 1
      })

    assert hello["notices_v"] == 1
    [target] = hello["targets"]

    base = %{
      coding_v: 2,
      executor_id: target["executor_id"],
      binding_revision: target["binding_revision"]
    }

    action = Map.merge(base, %{expected_rev: 0, action_window: hello["action_window"]})

    continue(ctx, Map.merge(action, %{type: "coding_continue", request_id: "connect"}))

    repo = ctx.opts[:repo]
    assert {:ok, home} = Repo.coding(:home_id, server: repo)
    s = %{repo: repo, owner: "main", home: home, executor_id: base.executor_id}
    :ok = CodeNotices.publish(s, 1)
    assert {:ok, [d]} = Repo.coding({:delivery, {:claim, 1000, 1}}, server: repo)
    opts = Keyword.merge(ctx.opts, epoch: 3, clock: fn -> 1001 end)
    assert :ok = Alert.deliver(d, opts)
    assert {:ok, line} = :gen_tcp.recv(ctx.socket, 0, 10_000)

    assert %{"type" => "coding_notice", "notice_id" => id, "revision" => 1} =
             golden_frame(Jason.decode!(line))

    mark =
      Map.merge(action, %{
        expected_rev: 1,
        notice_id: id,
        request_id: "seen",
        type: "coding_presented"
      })

    assert %{"result" => %{"presented" => true}} =
             ctx |> send_request(mark) |> result("coding_presented_result")

    assert %{"result" => %{"entries" => [shown], "sessions" => 1, "notice_cursor" => 1}} =
             ctx
             |> send_request(Map.merge(base, %{request_id: "recover", type: "coding_inbox"}))
             |> result("coding_inbox_result")

    assert %{"presented" => true, "alert" => nil, "unread" => 1, "task_id" => "task1"} = shown

    read =
      Map.merge(base, %{
        action_window: hello["action_window"],
        through: 1,
        task_id: "task1",
        request_id: "read",
        type: "coding_read"
      })

    :ok = :gen_tcp.send(ctx.socket, Jason.encode!(read) <> "\n")
    events = for _ <- 1..2, do: frame!(ctx)

    assert [%{"from_cursor" => 1, "notice_cursor" => 2, "removed" => ["task1"], "sessions" => 0}] =
             for(%{"type" => "coding_inbox_changed"} = e <- events, do: e)

    assert [%{"result" => %{"read" => 1, "through" => 1}}] =
             for(%{"result" => _} = e <- events, do: result(e, "coding_read_result"))
  end

  @studio "ex_" <> String.duplicate("b2", 16)
  @linked %{
    device_id: "studio",
    name: "Studio Two",
    connected: true,
    since: 1,
    offers: [%{id: "coding", state: :on, detail: "2.#{@studio}.1.11"}]
  }
  @away %{@linked | connected: false}

  # An app connected with the inbox of `host`, or of this computer, read.
  defp reading(ctx, host \\ nil) do
    hello = hello(ctx)
    [{connection, _}] = Registry.lookup(ctx.registry, {:code, "main"})
    host = host || hd(hello["targets"])["executor_id"]
    # The home's own Continue of a linked computer is over before this one, and told.
    if hello["unavailable"] != [], do: assert(%{"unavailable" => []} = frame!(ctx))
    settled(ctx, connection)
    scope = granted(ctx, connection, host)
    base = %{coding_v: 2, executor_id: host, binding_revision: scope.binding_revision}
    page = send_request(ctx, Map.merge(base, %{type: "coding_inbox", request_id: "page"}))

    assert %{"notice_cursor" => 0, "entries" => []} =
             result(page, "coding_inbox_result")["result"]

    settled(ctx, connection)
    %{connection: connection, scope: scope, base: base, host: host}
  end

  # Every look the connection has started is over and in its state.
  defp settled(ctx, connection, left \\ 8) when left > 0 do
    for pid <- Task.Supervisor.children(ctx.tasks) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 10_000
    end

    %{code: %{looks: looks}} = :sys.get_state(connection)
    if looks == %{}, do: :ok, else: settled(ctx, connection, left - 1)
  end

  # The device's grant, written as Continue writes it.
  defp granted(ctx, connection, host) do
    assert {:ok, scope} = Route.select(:sys.get_state(connection).code.scope, host)
    repo = [server: ctx.opts[:repo]]
    assert {:ok, :pending} = Repo.coding({:begin_continue, scope, "w"}, repo)
    assert {:ok, :granted} = Repo.coding({:grant_device, scope, "w"}, repo)
    scope
  end

  # What `Home.Sync` tells the apps once a change is committed.
  defp committed(app, seqs) do
    for seq <- seqs, do: :ok = CodeNotices.publish(app.scope, seq)
    announce(app, List.last(seqs))
  end

  defp announce(app, cursor),
    do: Activity.announce(app.scope, {:coding_cursor, app.host, cursor})

  test "what changes comes whole and from the app's own place, and only once it read the inbox",
       ctx do
    app = reading(ctx)
    committed(app, [1])

    assert %{"from_cursor" => 0, "notice_cursor" => 1, "removed" => [], "sessions" => 1} =
             first = frame!(ctx)

    assert [%{"task_id" => "task1", "status" => "completed", "unread" => 1}] = first["entries"]

    # An older page moves no place: the next frame still starts where the last ended.
    :ok = CodeNotices.publish(app.scope, 2, task: "task2")
    :ok = CodeNotices.publish(app.scope, 3, task: "task3")
    ask = Map.merge(app.base, %{type: "coding_inbox", request_id: "newest", limit: 1})
    {:ok, page} = Service.call(app.scope, Jason.decode!(Jason.encode!(ask)))
    older = Map.merge(ask, %{request_id: "older", before: page["next_before"]})
    assert %{"notice_cursor" => 3, "entries" => [_]} = send_request(ctx, older)["result"]
    announce(app, 3)
    assert %{"from_cursor" => 1, "notice_cursor" => 3, "entries" => [_, _]} = frame!(ctx)

    seen = Map.merge(app.base, %{through: 3, action_window: app.scope.window})
    :ok = send_line(ctx, Map.merge(seen, %{type: "coding_read", request_id: "all"}))
    frames = Enum.sort_by([frame!(ctx), frame!(ctx)], & &1["type"])
    assert [%{"removed" => gone, "sessions" => 0}, %{"result" => %{"read" => 3}}] = frames
    assert Enum.sort(gone) == ~w(task1 task2 task3)
  end

  defp send_line(ctx, event), do: :gen_tcp.send(ctx.socket, Jason.encode!(event) <> "\n")

  test "one look runs at a time, and what changes during it is in it or in one more", ctx do
    app = reading(ctx)
    for seq <- 1..3, do: :ok = CodeNotices.publish(app.scope, seq)
    :ok = :sys.suspend(ctx.opts[:repo])
    for cursor <- 1..3, do: announce(app, cursor)
    %{code: code} = :sys.get_state(app.connection)
    assert map_size(code.looks) == 1 and code.inboxes[app.host].stale
    :ok = :sys.resume(ctx.opts[:repo])
    assert %{"from_cursor" => 0, "notice_cursor" => 3, "entries" => [_, _, _]} = frame!(ctx)
    committed(app, [4])
    assert %{"from_cursor" => 3, "notice_cursor" => 4, "entries" => [_]} = frame!(ctx)
  end

  @tag linked: @linked, asked: true
  test "what changes while a look waits for its computer comes in the next one", ctx do
    app = reading(ctx, @studio)
    committed(app, [1])
    assert_receive {:asked, first}, 10_000
    committed(app, [2])
    assert %{code: %{looks: looks}} = :sys.get_state(app.connection)
    assert map_size(looks) == 1
    send(first, :answer)
    assert %{"from_cursor" => 0, "notice_cursor" => 1, "entries" => [_]} = frame!(ctx)
    assert_receive {:asked, second}, 10_000
    send(second, :answer)
    assert %{"from_cursor" => 1, "notice_cursor" => 2, "entries" => [entry]} = frame!(ctx)
    assert entry["task_id"] == "task2"
  end

  test "more than a page of changes asks for the first page again, and nothing follows until it is read",
       ctx do
    app = reading(ctx)
    committed(app, Enum.to_list(1..51))
    assert %{"reload" => true, "delayed" => false} = again = frame!(ctx)
    refute Map.has_key?(again, "entries")
    committed(app, [52])
    ask = Map.merge(app.base, %{type: "coding_inbox", request_id: "again"})
    assert %{"notice_cursor" => 52, "sessions" => 52} = send_request(ctx, ask)["result"]
    settled(ctx, app.connection)
    committed(app, [53])
    assert %{"from_cursor" => 52, "notice_cursor" => 53, "entries" => [_]} = frame!(ctx)
  end

  @tag linked: @linked
  test "an app hears when a linked computer's inbox falls behind and catches up, with nothing else changed",
       ctx do
    app = reading(ctx, @studio)
    late = {:coding_delayed, @studio}
    {:ok, _} = Registry.register(ctx.registry, {:caught_up, @studio}, nil)
    :ok = Activity.announce(app.scope, late)
    assert %{"delayed" => false, "from_cursor" => 0, "notice_cursor" => 0} = said = frame!(ctx)
    assert said["entries"] == [] and said["removed"] == []
    :ok = Activity.announce(app.scope, late)
    :ok = Registry.unregister(ctx.registry, {:caught_up, @studio})
    :ok = Activity.announce(app.scope, late)
    assert %{"delayed" => true, "notice_cursor" => 0} = frame!(ctx)

    # Its computer does not say what the session is called: the entry stands without a name.
    committed(app, [1])
    assert %{"entries" => [entry], "delayed" => true} = frame!(ctx)

    assert %{"agent" => "codex", "at" => 1_750_000_001, "title" => nil, "folder_name" => nil} =
             entry
  end

  defp link(ctx, change), do: Agent.update(ctx.linked, fn [c] -> [Map.merge(c, change)] end)

  # The app's open of a session, its answer delivered by hand.
  defp opened(ctx, connection, host, task),
    do: assert(%{"type" => "coding_result"} = answered(ctx, connection, host, task))

  defp answered(ctx, connection, host, task, type \\ "coding_open") do
    ref = make_ref()

    pending = %{
      "type" => type,
      "request_id" => task,
      "executor_id" => host,
      "task_id" => task,
      "binding_revision" => 1
    }

    :sys.replace_state(connection, &put_in(&1, [:code, :pending, ref], pending))
    send(connection, {ref, {:ok, %{task_id: task}}})
    assert %{"request_id" => ^task} = answer = frame!(ctx)
    answer
  end

  # `not_authorized` ends the app's access there, so only access that ended says it.
  @tag linked: @linked
  test "an answer whose computer dropped out as it came is withheld with that computer's reason",
       ctx do
    app = reading(ctx, @studio)
    off = %{id: "coding", state: :off, detail: nil}

    for {change, code} <- [
          {%{connected: false}, "executor_offline"},
          {%{offers: []}, "executor_unavailable"},
          {%{offers: [off]}, "link_denied"}
        ] do
      reached = Agent.get(ctx.linked, & &1)
      link(ctx, change)
      answer = answered(ctx, app.connection, @studio, "t-" <> code)
      assert %{"type" => "coding_error", "code" => ^code} = answer
      # The turn has started: an app told that it was refused would send it again.
      started = answered(ctx, app.connection, @studio, "s-" <> code, "coding_turn")
      assert %{"type" => "coding_error", "code" => "outcome_unknown"} = started
      Agent.update(ctx.linked, fn _away -> reached end)
    end

    assert {:ok, :revoked} = Repo.coding({:revoke_all, app.scope.device}, server: app.scope.repo)

    for type <- ~w(coding_open coding_turn) do
      answer = answered(ctx, app.connection, @studio, type, type)
      assert %{"type" => "coding_error", "code" => "not_authorized"} = answer
    end
  end

  @tag linked: @linked
  test "a computer that comes or goes is told once, its routes follow and what was open there ended",
       ctx do
    app = reading(ctx, @studio)
    changed = fn change -> link(ctx, change) && Route.changed(ctx.opts) end
    :ok = Route.changed(ctx.opts)
    assert %{"targets" => [here, %{"online" => true, "continued" => true}]} = frame!(ctx)
    granted(ctx, app.connection, here["executor_id"])
    :ok = Route.changed(ctx.opts)
    assert %{"targets" => [%{"continued" => true}, _]} = frame!(ctx)

    for {host, task} <- [{@studio, "t1"}, {here["executor_id"], "t2"}],
        do: opened(ctx, app.connection, host, task)

    held = &Registry.lookup(ctx.registry, {:open, app.scope.home, "main", &1, &2})
    assert [_] = held.(@studio, "t1")

    changed.(%{connected: false})
    assert %{"targets" => [_, %{"online" => false, "name" => "Studio Two"}]} = frame!(ctx)
    # The app's own look at the inbox there: a computer that is away is behind.
    assert held.(@studio, "t1") == []
    assert [_] = held.(here["executor_id"], "t2")

    # Nothing differs, so nothing is sent: the next frame is the computer back.
    for _ <- 1..3, do: :ok = Route.changed(ctx.opts)
    settled(ctx, app.connection)
    changed.(%{connected: true, since: 2})
    assert %{"targets" => [_, %{"online" => true}]} = frame!(ctx)
    # Gone and back between two looks: the frame still says so.
    opened(ctx, app.connection, @studio, "t3")
    changed.(%{since: 3})
    assert %{"targets" => [_, %{"online" => true}]} = frame!(ctx)
    assert held.(@studio, "t3") == []

    offers = [%{id: "coding", state: :on, detail: "2.#{@studio}.2.11"}]
    changed.(%{offers: offers})
    # The home tries it once more, as the computer is bound anew.
    waits(frame!(ctx))
    assert %{"targets" => [_, %{"binding_revision" => 2, "continued" => false}]} = frame!(ctx)
    # The app's inbox there was read under the old binding.
    assert %{"type" => "coding_error"} = ask(ctx, app.base, 1)
    assert %{"type" => "coding_error", "code" => "continue_required"} = ask(ctx, app.base, 2)
  end

  # A computer the home is continuing for the app, which is asked nothing of it.
  defp waits(frame) do
    assert [%{"executor_id" => @studio, "online" => true, "name" => name} = entry] =
             frame["unavailable"]

    assert entry["reason"] == "executor_unavailable"
    refute Enum.any?(frame["targets"], &(&1["executor_id"] == @studio))
    name
  end

  # The same once that ended, as the owner has to act on it or not.
  defp came(frame, continued) do
    assert %{"unavailable" => [], "targets" => [_here, %{"executor_id" => @studio} = target]} =
             frame

    assert target["online"] and target["continued"] == continued
    target["name"]
  end

  defp connection(ctx) do
    [{connection, _}] = Registry.lookup(ctx.registry, {:code, "main"})
    connection
  end

  defp relink(ctx, change) do
    link(ctx, change)
    :ok = Route.changed(ctx.opts)
  end

  @tag linked: @linked, acknowledges: [true]
  test "a linked computer whose switch is on is continued for the app, which asks nobody", ctx do
    hello = hello(ctx)
    waits(hello)
    assert_receive {:continued, %{"executor_id" => @studio, "type" => "coding_continue"}}, 10_000

    # Only its own computer is still asked about.
    now = frame!(ctx)
    came(now, true)
    assert hd(now["targets"]) == hd(hello["targets"])
    assert hd(now["targets"])["continued"] == false
  end

  @tag linked: @away, acknowledges: [true]
  test "a linked computer that comes in reach later is continued then", ctx do
    assert [_here, %{"online" => false, "continued" => false}] = hello(ctx)["targets"]
    settled(ctx, connection(ctx))
    refute_received {:continued, _}

    relink(ctx, %{connected: true})
    waits(frame!(ctx))
    assert_receive {:continued, %{"executor_id" => @studio}}, 10_000
    came(frame!(ctx), true)
  end

  @tag linked: @linked, code_device: {:phone, "phone"}
  test "a phone is not continued by the home: it asks the owner once", ctx do
    came(hello(ctx), false)
    settled(ctx, connection(ctx))
    relink(ctx, %{since: 2})
    came(frame!(ctx), false)
    settled(ctx, connection(ctx))
    refute_received {:continued, _}
  end

  @tag linked: @linked, acknowledges: [false, true]
  test "the home tries a computer once each time it comes in reach, whatever else changes", ctx do
    waits(hello(ctx))
    assert_receive {:continued, _}, 10_000
    came(frame!(ctx), false)

    for name <- ["Studio Three", "Studio Four"] do
      relink(ctx, %{name: name})
      assert came(frame!(ctx), false) == name
      settled(ctx, connection(ctx))
    end

    refute_received {:continued, _}

    relink(ctx, %{since: 2})
    waits(frame!(ctx))
    assert_receive {:continued, _}, 10_000
    came(frame!(ctx), true)
  end

  @tag linked: @linked, acknowledges: [:hold, true]
  test "a computer whose link came anew during a try is tried over the new one", ctx do
    waits(hello(ctx))
    assert_receive {:continuing, asking}, 10_000
    relink(ctx, %{since: 2, name: "Studio Five"})
    assert waits(frame!(ctx)) == "Studio Five"

    # The first try ends with its link, and nothing else is said of the computer.
    Process.exit(asking, :kill)
    assert_receive {:continuing, _}, 10_000
    came(frame!(ctx), true)
  end

  @tag linked: @linked, acknowledges: [:hold, false]
  test "a computer that took the Continue as its link came anew is asked nothing more", ctx do
    waits(hello(ctx))
    assert_receive {:continuing, asking}, 10_000
    relink(ctx, %{since: 2, name: "Studio Five"})
    waits(frame!(ctx))

    # What it took holds for the computer, whichever link it is on.
    send(asking, :answer)
    assert came(frame!(ctx), true) == "Studio Five"
    settled(ctx, connection(ctx))
    refute_received {:continuing, _}
  end

  @tag linked: @linked, acknowledges: [:hold]
  test "a look from before the computer answered does not bring the question back", ctx do
    waits(hello(ctx))
    assert_receive {:continuing, asking}, 10_000
    connection = connection(ctx)

    # That look found the computer not continued, and its answer is the last to come.
    scope = :sys.get_state(connection).code.scope
    assert {:ok, _, %{targets: [_, %{continued: false}]}} = before = Service.targets(scope)
    ref = make_ref()
    :sys.replace_state(connection, &put_in(&1, [:code, :looks, ref], {:targets, nil}))
    watch = Process.monitor(asking)
    send(asking, :answer)
    assert_receive {:DOWN, ^watch, :process, _, _}, 10_000
    send(connection, {ref, before})
    came(frame!(ctx), true)
  end

  # The end of a try is told from what the home knows by then, and no look has to
  # come through for it.
  for {answer, continued} <- [{:hold, true}, {:refuse, false}] do
    @tag linked: @linked, acknowledges: [answer]
    test "a try that ends (#{answer}) is told though no look at the computers works", ctx do
      name = waits(hello(ctx))
      assert_receive {:continuing, asking}, 10_000

      # The try goes on with the store it began with.
      :sys.replace_state(connection(ctx), fn state ->
        put_in(state.code.scope.repo, :"no_store_#{System.unique_integer([:positive])}")
      end)

      send(asking, :answer)
      assert came(frame!(ctx), unquote(continued)) == name
    end
  end

  @tag linked: @linked, acknowledges: [false, true]
  test "a computer that did not answer the home still takes the app's own Continue", ctx do
    hello = hello(ctx)
    came(frame!(ctx), false)
    settled(ctx, connection(ctx))

    request = %{
      type: "coding_continue",
      coding_v: 2,
      request_id: "mine",
      executor_id: @studio,
      binding_revision: 1,
      expected_rev: 0,
      action_window: hello["action_window"]
    }

    :ok = :gen_tcp.send(ctx.socket, Jason.encode!(request) <> "\n")
    frames = for _ <- 1..2, do: frame!(ctx)
    assert %{"request_id" => "mine"} = Enum.find(frames, &(&1["type"] == "coding_result"))
    came(Enum.find(frames, &(&1["type"] == "coding_targets")), true)
  end

  @tag linked: @linked
  test "a Continue the owner pressed is the only one on its way", ctx do
    hello(ctx)
    assert_receive {:continued, _}, 10_000
    came(frame!(ctx), false)
    settled(ctx, connection(ctx))

    # The owner's own is on its way as that computer's link comes anew.
    pressed = %{"type" => "coding_continue", "request_id" => "mine", "executor_id" => @studio}
    ref = make_ref()
    :sys.replace_state(connection(ctx), &put_in(&1, [:code, :pending, ref], pressed))
    relink(ctx, %{since: 2})
    came(frame!(ctx), false)
    settled(ctx, connection(ctx))
    refute_received {:continued, _}

    # It is answered, and a try of another computer ends before the look that says so.
    other = make_ref()
    looks = %{other => {{:continue, "other"}, nil}, make_ref() => {:targets, nil}}

    :sys.replace_state(connection(ctx), fn %{code: code} = state ->
      %{state | code: %{code | pending: Map.delete(code.pending, ref), looks: looks}}
    end)

    send(connection(ctx), {other, {:error, :executor_offline}})
    left = :sys.get_state(connection(ctx)).code.looks
    assert Map.values(left) == [{:targets, nil}]
  end

  defp ask(ctx, base, binding) do
    list = %{type: "coding_projects", request_id: "bound#{binding}", binding_revision: binding}
    send_request(ctx, Map.merge(base, list))
  end

  test "a real Code socket reads no chat, subscribes before scanning and stays read only until Continue",
       ctx do
    assert %{"type" => "coding_hello", "targets" => [target], "action_window" => window} =
             hello(ctx)

    assert target["name"] == "Studio Mac"
    refute target["continued"]
    assert Registry.lookup(ctx.registry, "main") == []

    read = %{
      type: "coding_list",
      coding_v: 2,
      request_id: "r1",
      executor_id: target["executor_id"],
      binding_revision: target["binding_revision"]
    }

    assert %{"type" => "coding_error", "code" => "continue_required"} = send_request(ctx, read)
    refute_received {:scan, _}

    first =
      Map.merge(read, %{
        type: "coding_continue",
        request_id: "r2",
        expected_rev: 0,
        action_window: window
      })

    assert %{"result" => %{"continued" => true}} = continue(ctx, first)

    assert_receive {:scan, "codex"}
    assert_receive {:scan, "claude"}
    assert %{"type" => "coding_result", "result" => %{"rows" => []}} = send_request(ctx, read)

    assert %{"type" => "coding_error"} =
             send_request(ctx, %{type: "msg", client_msg_id: "chat1", text: "start"})

    assert {:error, :closed} = :gen_tcp.recv(ctx.socket, 0, 10_000)
  end

  # A cursor holds the second it was read in, so two are the same only within one.
  @tag clock: 1_800_000_000
  test "an active list receives only changed rows and resumes with the same cursor", ctx do
    assert %{"targets" => [target], "action_window" => window} = hello(ctx)
    host = target["executor_id"]
    base = %{coding_v: 2, executor_id: host, binding_revision: target["binding_revision"]}

    grant =
      Map.merge(base, %{
        type: "coding_continue",
        request_id: "r1",
        expected_rev: 0,
        action_window: window
      })

    continue(ctx, grant)
    assert_receive {:observed, %{vendor: "codex"} = source}

    assert %{"result" => %{"change_cursor" => start, "rows" => []}} =
             send_request(ctx, Map.merge(base, %{type: "coding_list", request_id: "r2"}))

    row = %{
      native_id: "native_secret",
      folder_id: "checkout",
      root: ctx.home,
      cwd: ctx.home,
      updated_at: 100,
      source: "cli",
      agent: "codex",
      title: "New task",
      holder: "external"
    }

    assert {:ok, 1} =
             MachineStore.operation({:catalog, {:delta, source, [row]}}, server: ctx.store)

    :ok = Activity.signal(ctx.opts, {:index, source.home, source.owner}, {:coding_index, host})
    assert {:ok, line} = :gen_tcp.recv(ctx.socket, 0, 10_000)

    assert %{
             "type" => "coding_rows",
             "executor_id" => ^host,
             "change_cursor" => next,
             "rows" => [%{"task_id" => task, "revision" => 1, "title" => "New task"}],
             "more" => false
           } = frame = Jason.decode!(line)

    assert WireSchema.errors(frame, WireSchema.ref("coding_rows"), @schema) == []

    refute line =~ "native_secret"
    refute line =~ ctx.home
    assert next != start

    assert %{"result" => %{"change_cursor" => ^next, "rows" => [%{"task_id" => ^task}]}} =
             send_request(
               ctx,
               Map.merge(base, %{type: "coding_changes", cursor: start, request_id: "recovery"})
             )

    assert %{"result" => %{"rows" => [], "removed" => []}} =
             send_request(
               ctx,
               Map.merge(base, %{type: "coding_changes", cursor: next, request_id: "caught_up"})
             )

    assert :ok = Index.revoke(source, ctx.opts[:index])
    assert {:ok, updated} = :gen_tcp.recv(ctx.socket, 0, 10_000)

    assert %{"type" => "coding_changed", "executor_id" => ^host, "resync" => true} =
             changed!(updated)

    refute updated =~ "New task"

    assert %{"type" => "coding_error", "code" => "stale_page"} =
             send_request(
               ctx,
               Map.merge(base, %{type: "coding_changes", cursor: next, request_id: "stale"})
             )
  end

  # A connected app whose list no one has read yet, and a source to add rows to.
  defp unread(ctx) do
    assert %{"targets" => [target], "action_window" => window} = hello(ctx)
    host = target["executor_id"]
    base = %{coding_v: 2, executor_id: host, binding_revision: target["binding_revision"]}
    grant = %{type: "coding_continue", request_id: "r1", expected_rev: 0, action_window: window}
    continue(ctx, Map.merge(base, grant))
    assert_receive {:observed, %{vendor: "codex"} = source}
    [{connection, _}] = Registry.lookup(ctx.registry, {:code, "main"})
    scope = :sys.get_state(connection).code.scope
    %{base: base, host: host, source: source, connection: connection, scope: scope}
  end

  defp listed(ctx, app, fields \\ %{}) do
    ask = app.base |> Map.merge(%{type: "coding_list", request_id: "list"}) |> Map.merge(fields)
    assert %{"type" => "coding_result", "result" => page} = send_request(ctx, ask)
    page
  end

  # A read of the app's own that is made now and answered when `answer/2` says.
  defp asked(app, fields) do
    ask = app.base |> Map.merge(fields) |> Map.put(:request_id, "own")
    ask = ask |> Jason.encode!() |> Jason.decode!()
    {:ok, page} = Service.call(app.scope, ask)
    own = make_ref()
    :sys.replace_state(app.connection, &put_in(&1, [:code, :pending, own], ask))
    {own, page}
  end

  defp line!(ctx) do
    assert {:ok, line} = :gen_tcp.recv(ctx.socket, 0, 10_000)
    line
  end

  defp answer(ctx, app, {own, page}) do
    send(app.connection, {own, {:ok, page}})
    assert %{"request_id" => "own", "result" => shown} = frame!(ctx)
    shown
  end

  defp signalled(app), do: signalled(app, {:coding_index, app.host})
  defp signalled(app, event), do: :ok = Activity.announce(app.scope, event)
  defp watch(app), do: :sys.get_state(app.connection).code.watches[app.host]

  test "a change signalled while the app's own read is on its way still comes", ctx do
    app = unread(ctx)
    start = listed(ctx, app)["change_cursor"]
    added(ctx, app.source, "first")
    own = asked(app, %{type: "coding_changes", cursor: start})
    added(ctx, app.source, "second")
    :ok = :sys.suspend(ctx.store)
    signalled(app)
    assert %{busy: true} = watch(app)
    assert %{"change_cursor" => next, "rows" => [%{"title" => "first"}]} = answer(ctx, app, own)
    :ok = :sys.resume(ctx.store)

    assert %{"type" => "coding_rows", "from_cursor" => ^next, "rows" => [%{"title" => "second"}]} =
             frame!(ctx)

    # The read the signal began, from the place the app has left, tells it nothing.
    added(ctx, app.source, "third")
    signalled(app)
    assert %{"type" => "coding_rows", "rows" => [%{"title" => "third"}]} = frame!(ctx)
  end

  test "a change signalled while the app's first list is on its way follows it", ctx do
    app = unread(ctx)
    own = asked(app, %{type: "coding_list"})
    added(ctx, app.source, "first")
    signalled(app)
    assert %{"type" => "coding_changed", "executor_id" => _} = said = frame!(ctx)
    refute Map.has_key?(said, "status")
    assert %{"change_cursor" => next, "rows" => []} = answer(ctx, app, own)

    assert %{"type" => "coding_rows", "from_cursor" => ^next, "rows" => [%{"title" => "first"}]} =
             frame!(ctx)
  end

  # Both of the app's reads were made before the change its turn's end tells of.
  test "a turn that ends while two reads of the app's own are on their way is in a frame after them",
       ctx do
    app = unread(ctx)
    both = for _ <- 1..2, do: asked(app, %{type: "coding_list"})
    added(ctx, app.source, "first")
    signalled(app, {:coding_activity, app.host, "t1", :completed})
    assert %{"task_id" => "t1", "status" => "completed"} = changed!(line!(ctx))
    :ok = :sys.suspend(ctx.store)
    for own <- both, do: assert(%{"rows" => []} = answer(ctx, app, own))
    :ok = :sys.resume(ctx.store)
    assert %{"type" => "coding_rows", "rows" => [%{"title" => "first"}]} = frame!(ctx)
  end

  test "access that changes while the app's first list is on its way has it read again", ctx do
    app = unread(ctx)
    added(ctx, app.source, "first")
    own = asked(app, %{type: "coding_list"})
    grant = {:catalog, {:grant, app.source, "checkout", 1}}
    assert {:ok, :approved} = MachineStore.operation(grant, server: ctx.store)
    signalled(app, {:coding_refresh, app.host})
    assert %{"rows" => [%{"allowed_actions" => _}]} = answer(ctx, app, own)
    assert %{"resync" => true} = changed!(line!(ctx))
    assert [%{"title" => "first"}] = listed(ctx, app)["rows"]
  end

  test "an own read with no news does not end the reads a signal waits for", ctx do
    app = unread(ctx)
    start = listed(ctx, app)["change_cursor"]
    own = asked(app, %{type: "coding_changes", cursor: start})
    added(ctx, app.source, "first")
    :ok = :sys.suspend(ctx.store)
    for _ <- 1..2, do: signalled(app)
    assert %{busy: true, dirty: true} = watch(app)
    assert %{"change_cursor" => ^start, "rows" => []} = answer(ctx, app, own)
    assert %{busy: true, dirty: true} = watch(app)
    :ok = :sys.resume(ctx.store)
    assert %{"from_cursor" => ^start, "change_cursor" => next, "rows" => [_]} = frame!(ctx)
    assert %{"type" => "coding_rows", "from_cursor" => ^next, "rows" => []} = frame!(ctx)
  end

  test "a later page of the list leaves the app's place where its first page put it", ctx do
    app = unread(ctx)
    for name <- ["first", "second"], do: added(ctx, app.source, name)
    first = listed(ctx, app, %{limit: 1})
    added(ctx, app.source, "third")
    later = listed(ctx, app, %{limit: 1, cursor: first["next_cursor"]})
    start = first["change_cursor"]
    assert later["change_cursor"] != start
    signalled(app)

    assert %{"type" => "coding_rows", "from_cursor" => ^start, "rows" => [%{"title" => "third"}]} =
             frame!(ctx)
  end

  defp added(ctx, source, name) do
    row = %{
      native_id: "native_#{name}",
      folder_id: "checkout",
      root: ctx.home,
      cwd: ctx.home,
      updated_at: 100,
      source: "cli",
      agent: "codex",
      title: name,
      holder: "external"
    }

    assert {:ok, 1} =
             MachineStore.operation({:catalog, {:delta, source, [row]}}, server: ctx.store)
  end

  @tag slow: true
  test "an answer from a slow check is withheld after revocation", ctx do
    %{"targets" => [target], "action_window" => window} = hello(ctx)

    msg = %{
      type: "coding_continue",
      coding_v: 2,
      request_id: "slow",
      executor_id: target["executor_id"],
      binding_revision: 3,
      action_window: window,
      expected_rev: 0
    }

    :ok = :gen_tcp.send(ctx.socket, [Jason.encode!(msg), "\n"])
    assert_receive {:started, pid}, 10_000

    identity = %{
      device: "local_desktop",
      client: :desktop,
      role: :primary,
      caller: :independent,
      owner: "main"
    }

    assert {:ok, scope, _} = Service.open(identity, [epoch: 3] ++ ctx.opts)
    # Invalidate the durable grant in flight without relying on the socket
    # close event to suppress the late answer.
    assert {:ok, :revoked} = Repo.coding({:revoke_all, scope.device}, server: scope.repo)
    send(pid, :finish)
    assert {:ok, line} = :gen_tcp.recv(ctx.socket, 0, 10_000)
    assert %{"type" => "coding_error", "code" => "not_authorized"} = Jason.decode!(line)
  end

  @tag scope: :lists
  test "an unlabelled phone channel cannot escalate to Code", ctx do
    assert %{"type" => "error"} = hello(ctx)
    refute_received {:scan, _}
  end

  @tag descendant: true
  test "a command the daemon launched cannot open Code", ctx do
    assert %{"type" => "error"} = hello(ctx)
    refute_received {:scan, _}
  end

  test "an older version cannot select the scope", ctx do
    assert %{"type" => "error"} = hello(ctx, 7)
    refute_received {:scan, _}
  end
end
