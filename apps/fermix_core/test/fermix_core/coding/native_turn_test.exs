defmodule FermixCore.Coding.NativeTurnTest do
  @moduledoc """
  A turn through the real worker, the real Claude Code or Codex driver and
  the real live owner, fed by a script of the vendor's own frames.
  """
  use ExUnit.Case, async: true
  alias Exqlite.Sqlite3
  alias FermixCoding.Items
  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Executor.SessionDoor
  alias FermixCore.Coding.Executor.UsageCheck
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Home.Runs
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.Coding.Store.Segments
  alias FermixCore.EngineStop
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Harness.Workspace
  alias FermixCore.Memory.Repo
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.WireSchema
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  @session CodingDriver.claude_session()
  @rule "Bash(python3 -m unittest -v)"
  # Claude Code's own offer to always allow the unit tests in this project.
  @always %{
    "type" => "addRules",
    "behavior" => "allow",
    "destination" => "localSettings",
    "rules" => [%{"toolName" => "Bash", "ruleContent" => "python3 -m unittest -v"}]
  }
  @schema Path.expand("../../../priv/companion/coding.schema.json", __DIR__)
          |> File.read!()
          |> Jason.decode!()

  defmodule Relay do
    @moduledoc """
    Stands between a session and its machine store. Every request reaches
    the store as it was sent, so the store sees each caller and answers it
    itself, except the one each `{:hold, picks?}` rule holds for the test,
    once an `{:after, seen?}` rule before it has seen its request pass. A
    `{:pass, picks?}` rule tells the test once the store has served the
    request it picks.
    """
    use GenServer

    def start_link({store, test, rules}),
      do: GenServer.start_link(__MODULE__, %{store: store, test: test, rules: rules})

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(request, from, %{rules: [{:after, seen?} | rest]} = s) do
      forward(s.store, from, request)
      {:noreply, if(seen?.(request), do: %{s | rules: rest}, else: s)}
    end

    def handle_call(request, from, %{rules: [{:pass, picks?} | rest]} = s) do
      forward(s.store, from, request)

      if picks?.(request) do
        _served = :sys.get_state(s.store)
        send(s.test, {:passed, self(), request})
        {:noreply, %{s | rules: rest}}
      else
        {:noreply, s}
      end
    end

    def handle_call(request, from, %{rules: [{:hold, picks?} | rest]} = s) do
      if picks?.(request) do
        send(s.test, {:held, self(), from, request})
        {:noreply, %{s | rules: rest}}
      else
        forward(s.store, from, request)
        {:noreply, s}
      end
    end

    def handle_call(request, from, s) do
      forward(s.store, from, request)
      {:noreply, s}
    end

    @impl true
    def handle_cast(request, s) do
      GenServer.cast(s.store, request)
      {:noreply, s}
    end

    # The held request reaches the store, which answers its caller.
    @impl true
    def handle_info({:deliver, from, request}, s) do
      forward(s.store, from, request)
      {:noreply, s}
    end

    # The store commits the held request after its caller stopped waiting.
    def handle_info({:time_out, {caller, _tag} = from, request}, s) do
      forward(s.store, {caller, make_ref()}, request)
      _committed = :sys.get_state(s.store)
      GenServer.reply(from, {:error, {:store_unavailable, :timeout}})
      {:noreply, s}
    end

    defp forward(store, from, request), do: send(store, {:"$gen_call", from, request})
  end

  # One worker for the file, as an engine has one. A test that suspends its
  # worker is tagged `:own_worker`, and gets its own.
  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    root = SafeRm.make_tmp_dir!("coding-native")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    project = Path.join(root, "work")
    File.mkdir_p!(Path.join(project, ".git"))
    private = Path.join(root, "private")
    File.mkdir_p!(private)
    ledger = SafeRm.make_tmp_dir!("coding-native-store")
    on_exit(fn -> SafeRm.rm_rf!(ledger) end)
    db = MachineStore.path(ledger)
    store = start_supervised!({MachineStore, name: nil, path: db, open?: true})

    repo =
      start_supervised!(
        {Repo,
         name: nil,
         enabled: true,
         coding_store: store,
         database_path: Path.join(private, "home.db")}
      )

    own? = Map.get(ctx, :own_worker, false)
    runtime = CodingDriver.options(if(own?, do: [], else: [worker: ctx.worker]))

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

    opts =
      runtime ++
        [
          repo: repo,
          index: index,
          check: check,
          passive: check,
          computer_name: "Lab",
          always_on?: false,
          enabled?: fn -> true end,
          computers: fn -> {:ok, []} end,
          os_home: root,
          home: private,
          vendor_opts: [claude_config_dir: Path.join(root, "claude")],
          protected: []
        ]

    who = %{device: "phone", client: :phone, role: :primary, owner: "main", caller: :independent}
    assert {:ok, s, _} = Service.open(who, opts)
    assert {:ok, _} = Service.call(s, request(s, "continue", %{"expected_rev" => 0}))
    {:ok, _} = Registry.register(opts[:registry], {:index, s.home, s.owner}, s.device)
    history = Path.join(root, "claude/projects/work/#{@session}.jsonl")
    %{s: s, project: project, db: db, history: history}
  end

  # A scripted turn's launch. Its Claude Code keeps a transcript, and opens
  # the session `extra` names, for a test with more than one.
  defp scripted(ctx, agent, steps, extra) do
    {id, extra} = Map.pop(extra, :session)
    made = CodingDriver.provider(agent, steps, Map.put(extra, :history, ctx.history))

    fn task, req, opts ->
      with {:ok, launch} <- made.(task, req, opts), do: {:ok, naming(launch, id)}
    end
  end

  defp naming(launch, nil), do: launch

  defp naming(%{argv: [flag, script]} = launch, id),
    do: %{launch | argv: [flag, String.replace(script, @session, id)], session_id: id}

  # Starts a turn for `agent` whose CLI is `steps` with the prompt `text`;
  # returns its receipt.
  defp start(ctx, agent, steps, text \\ "Check the totals", extra \\ %{}) do
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, scripted(ctx, agent, steps, extra))}

    assert {:ok, %{"folders" => folders}} = Service.call(s, request(s, "folders"))
    assert %{"folder_id" => folder} = work = Enum.find(folders, &(&1["name"] == "work"))
    grant = request(s, "grant", %{"folder_id" => folder, "expected_rev" => work["revision"]})
    assert work["approved"] or match?({:ok, _}, Service.call(s, grant))

    turn = %{
      "text" => text,
      "intent" => "start",
      "agent" => agent,
      "folder_id" => folder,
      "expected_rev" => 0
    }

    assert {:ok, receipt} = Service.call(s, request(s, "turn", turn))
    receipt
  end

  defp detail(ctx, id) do
    assert {:ok, view} = Service.call(ctx.s, request(ctx.s, "open", %{"task_id" => id}))
    view
  end

  # Answers the one live card with the choice of `kind`.
  defp answer(ctx, receipt, kind, more \\ %{}) do
    assert %{"pending" => [card]} = view = detail(ctx, receipt["task_id"])
    answer(ctx, receipt, kind, card, view["revision"], more)
  end

  defp answer(ctx, receipt, kind, card, rev, more \\ %{}) do
    choice = Enum.find(card["choices"], &(&1["kind"] == kind))

    answer =
      request(ctx.s, "answer", %{
        "task_id" => receipt["task_id"],
        "turn_id" => receipt["turn_id"],
        "expected_rev" => rev,
        "decision_id" => card["decision_id"],
        "choice_id" => choice["id"],
        "digest" => card["digest"]
      })

    Service.call(ctx.s, Map.merge(answer, more))
  end

  defp lines(ctx, name) do
    ctx.project
    |> Path.join(name)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  defp claude(frame), do: Map.put(frame, "session_id", @session)

  defp claude_result,
    do:
      claude(%{
        "type" => "result",
        "subtype" => "success",
        "is_error" => false,
        "usage" => %{"input_tokens" => 10, "output_tokens" => 4}
      })

  # How Claude Code opens a turn, as `:started` opens the first.
  defp claude_opened(ctx) do
    claude(%{
      "type" => "system",
      "subtype" => "init",
      "cwd" => PathPolicy.canonical_path(ctx.project),
      "permissionMode" => "default",
      "model" => "fixture-model"
    })
  end

  defp codex(method, params),
    do: %{"method" => method, "params" => Map.put(params, "threadId", "thread-A")}

  # Claude Code 2.1.353's own frames for a login that expired and could not
  # be refreshed, as captured: a retry on 401, the message tagged
  # `authentication_failed`, and an error result with no HTTP status.
  defp refused_frames do
    Path.expand("../../fixtures/harness/claude_2_1_353_interactive_refused.jsonl", __DIR__)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
    |> Enum.filter(&(&1["type"] in ["assistant", "result"] or &1["subtype"] == "api_retry"))
    |> Enum.map(&claude/1)
  end

  test "a Claude turn whose login expired fails signed_out, in Claude Code's words", ctx do
    words = "Failed to authenticate: OAuth session expired and could not be refreshed"
    frames = refused_frames()
    assert [%{"subtype" => "api_retry"}, %{"error" => "authentication_failed"}, _] = frames
    receipt = start(ctx, "claude", [:handshake, :started | Enum.map(frames, &{:frame, &1})])
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000

    assert %{"last_result" => "failed", "failure" => "signed_out", "failure_message" => sentence} =
             detail(ctx, id)

    assert sentence == Protocol.failure_message("signed_out")
    assert detail(ctx, id)["vendor_message"] == words

    assert {:ok, %{"turns" => [turn]}} =
             Service.call(ctx.s, request(ctx.s, "details", %{"task_id" => id}))

    assert turn["vendor_message"] == words

    assert {:ok, %{"entries" => [%{"kind" => "login", "unread" => 1} = entry]}} =
             Service.call(ctx.s, request(ctx.s, "inbox"))

    refute inspect(entry) =~ "OAuth"
    assert length(lines(ctx, "sent")) == 1
    check = request(ctx.s, "check", %{"agent" => "claude"})
    assert {:ok, %{"ready" => true}} = Service.call(ctx.s, check)

    assert {:ok, %{"entries" => [%{"status" => "failed"}]}} =
             Service.call(ctx.s, request(ctx.s, "inbox"))
  end

  test "a Claude helper's approved step resolves its card and the turn completes", ctx do
    helper = %{"type" => "tool_use", "id" => "task-1", "name" => "Task", "input" => %{}}
    asked = %{"tool_name" => "Bash", "tool_use_id" => "b9", "input" => %{"command" => "make"}}
    ran = %{"type" => "tool_result", "tool_use_id" => "b9", "content" => "ok"}
    reported = %{"type" => "tool_result", "tool_use_id" => "task-1", "content" => "done"}

    steps = [
      :handshake,
      :started,
      {:frame, claude(%{"type" => "assistant", "message" => %{"content" => [helper]}})},
      {:frame,
       %{
         "type" => "control_request",
         "request_id" => "req-1",
         "request" => Map.put(asked, "subtype", "can_use_tool")
       }},
      {:read, "answers"},
      {:frame,
       claude(%{
         "type" => "user",
         "parent_tool_use_id" => "task-1",
         "message" => %{"content" => [ran]}
       })},
      {:frame, claude(%{"type" => "user", "message" => %{"content" => [reported]}})},
      {:frame, claude_result()}
    ]

    receipt = start(ctx, "claude", steps)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:ok, %{"accepted" => true}} = answer(ctx, receipt, "allow_once")
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert %{"last_result" => "completed", "failure" => nil, "pending" => []} = detail(ctx, id)

    assert [%{"response" => %{"request_id" => "req-1", "response" => %{"behavior" => "allow"}}}] =
             lines(ctx, "answers")
  end

  # The step an answer allows can run for minutes, and Claude Code says
  # nothing of the answer itself.
  test "a turn runs again as soon as its Claude question is answered", ctx do
    steps = [:handshake, :started, {:frame, make_asked(1)}, {:read, "answers"}, {:read, "rest"}]
    receipt = start(ctx, "claude", steps)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert %{"activity" => "needs_answer"} = detail(ctx, id)
    assert {:ok, %{"accepted" => true}} = answer(ctx, receipt, "allow_once")
    assert_receive {:coding_activity, _, ^id, :resolved}, 15_000
    assert %{"activity" => "running", "pending" => []} = detail(ctx, id)
    stop(ctx, receipt)
  end

  # Claude Code can ask for several steps of one message at a time. The cards
  # list in the order they were asked, so a new one never takes the place of
  # the one the owner is reading.
  test "questions open at once list oldest first, and the turn waits for the last", ctx do
    asks = for n <- 1..8, do: {:frame, make_asked(n)}
    reads = [read: "first", read: "last", read: "rest"]
    receipt = start(ctx, "claude", [:handshake, :started] ++ asks ++ reads)
    id = receipt["task_id"]
    for _ <- 1..8, do: assert_receive({:coding_activity, _, ^id, :needs_input}, 15_000)

    assert %{"pending" => [first | others] = cards, "revision" => rev} = detail(ctx, id)
    assert Enum.map(cards, & &1["detail"]) == Enum.map(1..8, &"make part#{&1}")
    assert {:ok, %{"accepted" => true}} = answer(ctx, receipt, "allow_once", first, rev)
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    refute_received {:coding_activity, _, ^id, :resolved}
    assert %{"activity" => "needs_answer", "pending" => ^others} = detail(ctx, id)
    stop(ctx, receipt)
    assert [%{"response" => %{"request_id" => "req-1"}}] = lines(ctx, "first")
  end

  test "a turn runs again once the last of two questions is answered", ctx do
    asks = for n <- 1..2, do: {:frame, make_asked(n)}
    reads = [read: "first", read: "last", read: "rest"]
    receipt = start(ctx, "claude", [:handshake, :started] ++ asks ++ reads)
    id = receipt["task_id"]
    for _ <- 1..2, do: assert_receive({:coding_activity, _, ^id, :needs_input}, 15_000)

    assert %{"pending" => [first, second], "revision" => rev} = detail(ctx, id)
    assert {:ok, %{"accepted" => true}} = answer(ctx, receipt, "allow_once", first, rev)
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert %{"pending" => [^second], "revision" => rev} = detail(ctx, id)
    assert {:ok, %{"accepted" => true}} = answer(ctx, receipt, "deny", second, rev)
    assert_receive {:coding_activity, _, ^id, :resolved}, 15_000
    assert %{"activity" => "running", "pending" => []} = detail(ctx, id)
    stop(ctx, receipt)
    sent = for name <- ~w(first last), line <- lines(ctx, name), do: line["response"]
    assert ["req-1", "req-2"] == Enum.map(sent, & &1["request_id"])
    assert ["allow", "deny"] == Enum.map(sent, & &1["response"]["behavior"])
  end

  # Its program is told so in the words of the no, which it goes on after.
  test "Claude in a run that a job started is told that nobody is there to answer", ctx do
    said = %{"content" => [%{"type" => "text", "text" => "I left the part out."}]}

    steps = [
      :handshake,
      :started,
      {:frame, make_asked(1)},
      {:read, "answers"},
      {:frame, claude(%{"type" => "assistant", "message" => said})},
      {:frame, claude_result()}
    ]

    assert {:ok, [root]} = Workspace.physical_roots([ctx.project])

    run = %{
      id: "hr_pear",
      vendor: "claude",
      status: "starting",
      worktree_root: root,
      lock_roots: [root],
      origin_kind: "scheduled",
      parent_job_id: "job-7",
      vendor_config: VendorConfig.fingerprint([root], root)
    }

    one_shot = &MachineStore.operation({:one_shot, ctx.s.executor_id, &1}, server: ctx.s.store)
    assert {:ok, :reserved} = one_shot.({:start, run, OneShot.claim(run, ctx.s.home, 4)})
    opts = Keyword.put(ctx.s.opts, :prepare, scripted(ctx, "claude", steps, %{}))
    work = %{agent: "claude", folder: root, text: "Check the totals", limit_ms: 1_800_000}
    assert {:ok, %{task_id: id}} = Runs.start(run, work, opts)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    refute_received {:coding_activity, _, ^id, :needs_input}

    assert [%{"response" => %{"request_id" => "req-1", "response" => told}}] =
             lines(ctx, "answers")

    assert %{"behavior" => "deny", "interrupt" => false, "message" => message} = told
    assert message == "Nobody is there to answer, so this was not allowed."
    assert {:ok, %{status: "completed", report: report}} = one_shot.({:read, run.id})
    assert report["reply"] == "I left the part out."
    assert %{"nobody" => 1, "steps" => [%{"detail" => "make part1"}]} = report["refused"]
  end

  # Claude Code asks to start the plan it made, in a turn whose launch names a mode that a
  # yes can go on in. The app that answers it can send a reason.
  defp plan_asked(ctx) do
    call = %{
      "subtype" => "can_use_tool",
      "tool_name" => "ExitPlanMode",
      "tool_use_id" => "p1",
      "input" => %{"plan" => "Prune the north row first."}
    }

    ask = {:frame, %{"type" => "control_request", "request_id" => "req-1", "request" => call}}
    steps = [:handshake, :started, ask, {:read, "answers"}, {:read, "rest"}]
    extra = %{modes_after_plan: ["acceptEdits"]}
    receipt = start(ctx, "claude", steps, "Plan the pruning", extra)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    receipt
  end

  # What Claude Code was told of the one thing it asked, once the turn is over.
  defp told_of_plan(ctx) do
    assert [%{"response" => %{"request_id" => "req-1", "response" => told}}] =
             lines(ctx, "answers")

    told
  end

  defp gives_reasons(ctx),
    do: %{ctx | s: %{ctx.s | opts: Keyword.put(ctx.s.opts, :draws_reason, true)}}

  test "a plan approved into another mode goes on in it, and the session keeps that mode", ctx do
    receipt = plan_asked(ctx)
    id = receipt["task_id"]
    assert %{"mode" => "manual"} = detail(ctx, id)
    assert {:ok, %{"accepted" => true}} = answer(ctx, receipt, "allow_session")
    assert_receive {:coding_activity, _, ^id, :resolved}, 15_000
    assert %{"mode" => "acceptEdits", "pending" => []} = detail(ctx, id)
    {pid, _} = owner(ctx, id)
    assert %{"mode" => "acceptEdits"} = :sys.get_state(pid).c.permissions
    stop(ctx, receipt)
    set = %{"type" => "setMode", "mode" => "acceptEdits", "destination" => "session"}
    assert %{"behavior" => "allow", "updatedPermissions" => [^set]} = told_of_plan(ctx)
  end

  test "the owner's reason to keep planning reaches Claude, from an app that can send one", ctx do
    receipt = plan_asked(ctx)
    id = receipt["task_id"]

    shown = fn ctx ->
      assert %{"pending" => [%{"decision_id" => card}]} = opened = detail(ctx, id)

      ask = fn type, more ->
        Service.call(ctx.s, request(ctx.s, type, Map.put(more, "task_id", id)))
      end

      assert {:ok, live} = ask.("live", %{"after_seq" => 0})
      assert {:ok, whole} = ask.("decision", %{"decision_id" => card})

      for c <- opened["pending"] ++ live["pending"] ++ [whole],
          do: Enum.map(c["choices"], & &1["reason"])
    end

    for none <- shown.(ctx), do: assert(none == [nil, nil, nil, nil])
    ctx = gives_reasons(ctx)
    for one <- shown.(ctx), do: assert(one == [nil, nil, true, nil])

    # Only the choice that says so takes one, and the card waits on.
    why = %{"reason" => "Use oak"}
    assert answer(ctx, receipt, "allow_once", why) == {:error, :invalid_choice}
    assert answer(ctx, receipt, "cancel", why) == {:error, :invalid_choice}
    key = {:index, ctx.s.home, ctx.s.owner}
    {:ok, _} = Registry.register(ctx.s.opts[:registry], key, ctx.s.client)
    assert {:ok, %{"accepted" => true}} = answer(ctx, receipt, "deny", why)
    assert_receive {:coding_activity, _, ^id, :resolved}, 15_000
    assert %{"activity" => "running", "mode" => "manual"} = detail(ctx, id)

    # The words come live behind the card's end, as the second thing the owner said.
    assert_receive {:coding_progress, _, ^id, 2}, 15_000
    assert ["Plan the pruning", "Use oak"] = for(said <- live_items(ctx, id), do: said["text"])
    stop(ctx, receipt)
    assert %{"behavior" => "deny", "message" => message} = told_of_plan(ctx)
    assert String.ends_with?(message, "the user said:\nUse oak")
  end

  @water %{
    "type" => "tool_use",
    "id" => "b1",
    "name" => "Bash",
    "input" => %{"command" => "make water", "run_in_background" => true}
  }

  # A command Claude Code left running in the background, by its step, and what a turn that
  # waits at a card says behind it: whoever hears of the card can see both.
  defp left_running do
    started = %{
      "type" => "system",
      "subtype" => "task_started",
      "task_id" => "shell-1",
      "tool_use_id" => "b1",
      "task_type" => "local_bash",
      "description" => "Water the north row"
    }

    used = %{"type" => "assistant", "message" => %{"content" => [@water]}}
    [{:frame, claude(used)}, {:frame, claude(started)}, {:frame, asked("req-1", "b2")}]
  end

  defp asked(id, use) do
    call = %{"subtype" => "can_use_tool", "tool_name" => "Bash", "tool_use_id" => use}
    call = Map.put(call, "input", %{"command" => "make prune"})
    %{"type" => "control_request", "request_id" => id, "request" => call}
  end

  defp stops_steps(ctx),
    do: %{ctx | s: %{ctx.s | opts: Keyword.put(ctx.s.opts, :draws_stop_step, true)}}

  defp viewed(ctx, id) do
    live = request(ctx.s, "live", %{"task_id" => id, "after_seq" => 0})
    assert {:ok, view} = Service.call(ctx.s, live)
    view
  end

  defp stop_step(ctx, receipt, step, rev \\ nil) do
    id = receipt["task_id"]

    Service.call(
      ctx.s,
      request(ctx.s, "stop_step", %{
        "task_id" => id,
        "turn_id" => receipt["turn_id"],
        "item_id" => step,
        "expected_rev" => rev || detail(ctx, id)["revision"]
      })
    )
  end

  test "a command left in the background is stopped by itself, and the turn goes on", ctx do
    ended = %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "shell-1",
      "tool_use_id" => "b1",
      "status" => "stopped"
    }

    after_it = [{:frame, claude(ended)}, {:frame, asked("req-2", "b3")}, {:read, "rest"}]
    steps = [:handshake, :started] ++ left_running() ++ [{:asked, "stops", :accepted} | after_it]
    receipt = start(ctx, "claude", steps)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    for view <- [viewed(ctx, id), detail(ctx, id)], do: refute(is_map_key(view, "stoppable"))

    ctx = stops_steps(ctx)
    opened = detail(ctx, id)

    for {view, shape} <- [
          {viewed(ctx, id), "coding_live_result"},
          {opened, "coding_open_result"}
        ] do
      assert view["stoppable"] == ["b1"]
      assert WireSchema.errors(view, WireSchema.ref(shape), @schema) == []
    end

    # Only a step that left something running, at the revision the owner saw.
    assert {:error, :step_not_stopped} = stop_step(ctx, receipt, "b2")
    assert {:error, {:stale_revision, _}} = stop_step(ctx, receipt, "b1", 99)
    assert {:ok, %{"accepted" => true}} = stop_step(ctx, receipt, "b1")

    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert %{"pending" => [_, _], "seq" => seq} = now = viewed(ctx, id)
    refute is_map_key(now, "stoppable")
    assert seq > opened["seq"]
    stop(ctx, receipt)
    assert [%{"request" => asked}] = lines(ctx, "stops")
    assert asked == %{"subtype" => "stop_task", "task_id" => "shell-1"}
  end

  test "a command that Claude Code did not stop is told as that, and its words to the log", ctx do
    words = "No running task shell-1"

    steps =
      [:handshake, :started] ++ left_running() ++ [{:asked, "stops", words}, {:read, "rest"}]

    ctx = stops_steps(ctx)
    receipt = start(ctx, "claude", steps)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :step_not_stopped} = stop_step(ctx, receipt, "b1")
      end)

    assert log =~ "#{receipt["turn_id"]}: claude did not stop a step (#{words})"
    assert %{"stoppable" => ["b1"]} = viewed(ctx, id)
    stop(ctx, receipt)
  end

  # Its driver takes no such request, which would end the turn there.
  test "a Codex turn has no step to stop by itself, and goes on when it is asked", ctx do
    ask = %{
      "id" => 7,
      "method" => "item/commandExecution/requestApproval",
      "params" => %{"threadId" => "thread-A", "turnId" => "turn-A", "command" => "make"}
    }

    ctx = stops_steps(ctx)
    receipt = start(ctx, "codex", [:handshake, :started, {:frame, ask}, {:read, "rest"}])
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:error, :step_not_stopped} = stop_step(ctx, receipt, "b1")
    assert %{"pending" => [_card]} = viewed(ctx, id)
    stop(ctx, receipt)
  end

  test "a turn that ends before Claude Code answers a stop says that nothing was stopped", ctx do
    gone = %{"type" => "control_cancel_request", "request_id" => "req-1"}
    last = [{:read, "stops"}, {:frame, gone}, {:frame, claude_result()}, {:read, "rest"}]
    steps = [:handshake, :started] ++ left_running() ++ last
    ctx = stops_steps(ctx)
    receipt = start(ctx, "claude", steps)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:error, :step_not_stopped} = stop_step(ctx, receipt, "b1")
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    refute is_map_key(viewed(ctx, id), "stoppable")
  end

  test "the owner's reason to keep planning is their next message to Codex, in the same turn",
       ctx do
    ctx = gives_reasons(ctx)
    item = &codex("item/completed", %{"turnId" => &1, "item" => &2})
    words = [%{"type" => "text", "text" => "Use oak"}]

    ask = %{
      "id" => 7,
      "method" => "item/commandExecution/requestApproval",
      "params" => %{"threadId" => "thread-A", "turnId" => "turn-B", "command" => "make"}
    }

    steps = [
      :handshake,
      :started,
      {:frame, item.("turn-A", %{"id" => "p", "type" => "plan", "text" => "Prune it."})},
      {:frame, done("turn-A")},
      {:read, "next"},
      {:frame, %{"id" => 5, "result" => %{"turn" => %{"id" => "turn-B"}}}},
      {:frame, item.("turn-B", %{"id" => "m", "type" => "userMessage", "content" => words})},
      {:frame, ask},
      {:read, "rest"}
    ]

    extra = %{plan_mode: true, permissions: %{"mode" => "plan"}}
    receipt = start(ctx, "codex", steps, "Plan the pruning", extra)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:ok, %{"accepted" => true}} = answer(ctx, receipt, "deny", %{"reason" => "Use oak"})
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000

    # Their words, once, in the turn of Codex's that they started.
    turn = Segments.reference(id, "turn-B")
    assert [%{"text" => "Plan the pruning"}, said] = live_items(ctx, id)
    assert %{"text" => "Use oak", "turn_ref" => ^turn} = said
    refute is_map_key(said, "from")
    stop(ctx, receipt)
    assert [%{"method" => "turn/start", "params" => sent}] = lines(ctx, "next")
    assert %{"collaborationMode" => %{"mode" => "plan"}} = sent
  end

  defp make_asked(n) do
    request = %{
      "subtype" => "can_use_tool",
      "tool_name" => "Bash",
      "tool_use_id" => "b#{n}",
      "input" => %{"command" => "make part#{n}"}
    }

    %{"type" => "control_request", "request_id" => "req-#{n}", "request" => request}
  end

  # Claude Code asks to run the unit tests as call `use`, offering, when
  # `offer` is true, to always allow them in this project's local settings.
  defp tests_asked(id, use, offer) do
    request = %{
      "subtype" => "can_use_tool",
      "tool_name" => "Bash",
      "tool_use_id" => use,
      "input" => %{"command" => "python3 -m unittest -v"},
      "permission_suggestions" => if(offer, do: [@always], else: [])
    }

    {:frame, %{"type" => "control_request", "request_id" => id, "request" => request}}
  end

  defp tests_ran(use) do
    ran = %{"type" => "tool_result", "tool_use_id" => use, "content" => "OK"}
    {:frame, claude(%{"type" => "user", "message" => %{"content" => [ran]}})}
  end

  # The local settings as Claude Code writes them, holding `rules`.
  defp saved(rules),
    do: {:write, ".claude/settings.local.json", Jason.encode!(%{permissions: %{allow: rules}})}

  # Confirms the live card's "Always allow" through its rule preview, as an app does.
  defp always(ctx, receipt) do
    assert %{"pending" => [card], "revision" => rev} = detail(ctx, receipt["task_id"])
    choice = Enum.find(card["choices"], &(&1["kind"] == "save_rule"))

    input = %{
      "task_id" => receipt["task_id"],
      "turn_id" => receipt["turn_id"],
      "expected_rev" => rev,
      "decision_id" => card["decision_id"],
      "choice_id" => choice["id"],
      "digest" => card["digest"]
    }

    preview = request(ctx.s, "rule_preview", input)
    assert {:ok, %{"confirmation_id" => token}} = Service.call(ctx.s, preview)
    Service.call(ctx.s, request(ctx.s, "answer", Map.put(input, "confirmation_id", token)))
  end

  test "an Always allow the owner confirmed leaves the rest of its turn and its settings alone",
       ctx do
    steps = [
      :handshake,
      :started,
      tests_asked("req-1", "b1", true),
      {:read, "answers"},
      saved([@rule]),
      tests_ran("b1"),
      tests_asked("req-2", "b2", false),
      {:read, "answers"},
      tests_ran("b2"),
      {:frame, claude_result()},
      {:read, "next"}
    ]

    receipt = start(ctx, "claude", steps)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:ok, %{"accepted" => true}} = always(ctx, receipt)
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:ok, %{"accepted" => true}} = answer(ctx, receipt, "allow_once")
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert %{"last_result" => "completed", "configuration_pending" => false} = detail(ctx, id)
    assert [first, _second] = lines(ctx, "answers")
    assert get_in(first, ~w(response response updatedPermissions)) == [@always]
    kept_as_now(ctx, id)
  end

  # The kept session goes by the settings as they are now, so the next message
  # goes to it and not to a new process.
  defp kept_as_now(ctx, id) do
    {pid, _} = owner(ctx, id)
    dir = PathPolicy.canonical_path(ctx.project)
    assert {:ok, files} = VendorConfig.project(dir, dir)
    assert %{rest: {:idle, _}, loaded: %{fingerprint: kept}} = :sys.get_state(pid)
    assert kept == Protocol.digest(files)
  end

  test "a rule the owner confirmed and Claude Code saves after its last answer is no settings change",
       ctx do
    steps = [
      :handshake,
      :started,
      tests_asked("req-1", "b1", true),
      {:read, "answers"},
      saved([@rule]),
      tests_ran("b1"),
      {:frame, claude_result()},
      {:read, "next"}
    ]

    receipt = start(ctx, "claude", steps)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:ok, %{"accepted" => true}} = always(ctx, receipt)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert %{"last_result" => "completed", "configuration_pending" => false} = detail(ctx, id)
    kept_as_now(ctx, id)
  end

  test "settings that gain more than the rule the owner confirmed wait for a review", ctx do
    steps = [
      :handshake,
      :started,
      tests_asked("req-1", "b1", true),
      {:read, "answers"},
      saved([@rule, "Bash(curl:*)"]),
      tests_ran("b1"),
      tests_asked("req-2", "b2", false),
      {:read, "answers"}
    ]

    receipt = start(ctx, "claude", steps)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:ok, %{"accepted" => true}} = always(ctx, receipt)
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:error, :vendor_config_changed} = answer(ctx, receipt, "allow_once")
    stop(ctx, receipt)
    assert %{"configuration_pending" => true} = detail(ctx, id)
  end

  test "project settings that change with no rule confirmed wait for a review", ctx do
    steps = [
      :handshake,
      :started,
      tests_asked("req-1", "b1", true),
      {:read, "answers"},
      saved([@rule]),
      tests_ran("b1"),
      tests_asked("req-2", "b2", false),
      {:read, "answers"}
    ]

    receipt = start(ctx, "claude", steps)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:ok, %{"accepted" => true}} = answer(ctx, receipt, "allow_once")
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:error, :vendor_config_changed} = answer(ctx, receipt, "allow_once")
    stop(ctx, receipt)
    assert %{"configuration_pending" => true} = detail(ctx, id)
  end

  # A computer with room for several sessions.
  defp roomy(ctx),
    do: put_in(ctx.s.opts, Keyword.put(ctx.s.opts, :total_memory_bytes, 16 * 1024 ** 3))

  @sessions %{
    "other" => "11111111-1111-4111-8111-111111111111",
    "third" => "33333333-3333-4333-8333-333333333333"
  }

  # A session of the same folder, at a question of its own.
  defp beside(ctx, name) do
    steps = [
      :handshake,
      :started,
      tests_asked("req-#{name}", "b-#{name}", false),
      {:read, name},
      {:frame, claude_result()}
    ]

    id = start(ctx, "claude", steps, "Check the totals", %{session: @sessions[name]})["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    id
  end

  defp turn_of(ctx, id), do: %{"task_id" => id, "turn_id" => detail(ctx, id)["active_turn_id"]}

  test "an Always allow confirmed in one session keeps out no other at work or to start in its folder",
       ctx do
    ctx = roomy(ctx)
    other = beside(ctx, "other")

    steps = [
      :handshake,
      :started,
      tests_asked("req-1", "b1", true),
      {:read, "answers"},
      saved([@rule]),
      tests_ran("b1"),
      tests_asked("req-2", "b2", false),
      {:read, "answers"},
      {:frame, claude_result()}
    ]

    receipt = start(ctx, "claude", steps)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:ok, %{"accepted" => true}} = always(ctx, receipt)
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000

    # The rule is saved, and the session it was confirmed in has not looked since.
    third = beside(ctx, "third")

    for task <- [other, third, id] do
      assert {:ok, %{"accepted" => true}} = answer(ctx, turn_of(ctx, task), "allow_once")
      assert_receive {:coding_activity, _, ^task, :completed}, 15_000
      assert %{"last_result" => "completed", "configuration_pending" => false} = detail(ctx, task)
    end
  end

  test "a startup file one session changes holds every session of its folder until it is reviewed, which waits for none",
       ctx do
    ctx = roomy(ctx)
    other = beside(ctx, "other")

    steps = [
      :handshake,
      :started,
      tests_asked("req-1", "b1", false),
      {:read, "answers"},
      saved([@rule]),
      tests_ran("b1"),
      tests_asked("req-2", "b2", false),
      {:read, "answers"},
      {:frame, claude_result()}
    ]

    receipt = start(ctx, "claude", steps)
    id = receipt["task_id"]
    folder = detail(ctx, id)["folder_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:ok, %{"accepted" => true}} = answer(ctx, receipt, "allow_once")
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000

    for task <- [id, other],
        do:
          assert({:error, :vendor_config_changed} = answer(ctx, turn_of(ctx, task), "allow_once"))

    late = %{"text" => "Hi", "intent" => "start", "agent" => "claude", "expected_rev" => 0}
    late = request(ctx.s, "turn", Map.put(late, "folder_id", folder))
    assert {:error, :vendor_config_changed} = Service.call(ctx.s, late)

    look = request(ctx.s, "configuration", %{"folder_id" => folder})
    assert {:ok, %{"pending" => true, "changes" => changes} = view} = Service.call(ctx.s, look)
    assert [%{"name" => ".claude/settings.local.json", "change" => "created"}] = changes

    accept = %{"expected_rev" => view["revision"], "digest" => view["digest"]}
    accept = request(ctx.s, "acknowledge", Map.put(accept, "folder_id", folder))
    assert {:ok, %{"accepted" => true}} = Service.call(ctx.s, accept)
    assert {:ok, %{"pending" => false, "changes" => []}} = Service.call(ctx.s, look)

    third = beside(ctx, "third")

    for task <- [other, third, id] do
      assert {:ok, %{"accepted" => true}} = answer(ctx, turn_of(ctx, task), "allow_once")
      assert_receive {:coding_activity, _, ^task, :completed}, 15_000
      assert %{"last_result" => "completed", "configuration_pending" => false} = detail(ctx, task)
    end
  end

  test "a Codex helper's approved command resolves its card and the turn completes", ctx do
    activity = fn kind ->
      %{
        "item" => %{
          "type" => "subAgentActivity",
          "kind" => kind,
          "agentThreadId" => "helper-1",
          "agentPath" => "/root/count"
        },
        "turnId" => "turn-A"
      }
    end

    ask = %{
      "id" => 7,
      "method" => "item/commandExecution/requestApproval",
      "params" => %{"threadId" => "helper-1", "turnId" => "helper-turn", "command" => "make"}
    }

    resolved = %{
      "method" => "serverRequest/resolved",
      "params" => %{"threadId" => "helper-1", "requestId" => 7}
    }

    done = %{"turn" => %{"id" => "turn-A", "status" => "completed"}}

    steps = [
      :handshake,
      :started,
      {:frame, codex("item/started", activity.("started"))},
      {:frame, ask},
      {:read, "answers"},
      {:frame, resolved},
      {:frame, codex("item/completed", activity.("completed"))},
      {:frame, codex("turn/completed", done)}
    ]

    receipt = start(ctx, "codex", steps)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:ok, %{"accepted" => true}} = answer(ctx, receipt, "allow_once")
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert %{"last_result" => "completed", "failure" => nil, "pending" => []} = detail(ctx, id)
    assert [%{"id" => 7, "result" => %{"decision" => "accept"}}] = lines(ctx, "answers")
  end

  test "every item a live app follows names its turn, as history names it", ctx do
    said = %{"type" => "agentMessage", "id" => "m1", "text" => "Totals checked"}

    ask = %{
      "id" => 7,
      "method" => "item/commandExecution/requestApproval",
      "params" => %{"threadId" => "thread-A", "turnId" => "turn-A", "command" => "make"}
    }

    done = %{"turn" => %{"id" => "turn-A", "status" => "completed"}}

    steps = [
      :handshake,
      :started,
      {:frame, codex("item/completed", %{"item" => said, "turnId" => "turn-A"})},
      {:frame, ask},
      {:read, "answers"},
      {:frame, codex("serverRequest/resolved", %{"requestId" => 7})},
      {:frame, codex("turn/completed", done)}
    ]

    receipt = start(ctx, "codex", steps)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    live = request(ctx.s, "live", %{"task_id" => id, "after_seq" => 0})
    assert {:ok, %{"items" => [_ | _] = items}} = Service.call(ctx.s, live)
    turn = Segments.reference(id, "turn-A")

    assert [%{"item_id" => "m1", "turn_ref" => ^turn}] =
             Enum.filter(items, &(&1["kind"] == "reply"))

    assert Enum.all?(items, &(&1["turn_ref"] == turn))
    assert {:ok, %{"accepted" => true}} = answer(ctx, receipt, "allow_once")
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
  end

  test "a Codex turn records the model it was rerouted to, not the one it asked for", ctx do
    rerouted = %{
      "turnId" => "turn-A",
      "fromModel" => "fixture-model",
      "toModel" => "fixture-safer",
      "reason" => "highRiskCyberActivity"
    }

    done = %{"turn" => %{"id" => "turn-A", "status" => "completed"}}

    steps = [
      :handshake,
      :started,
      {:frame, codex("model/rerouted", rerouted)},
      {:frame, codex("turn/completed", done)}
    ]

    receipt = start(ctx, "codex", steps)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert %{"last_result" => "completed", "observed_model" => "fixture-safer"} = detail(ctx, id)
  end

  # The engine's half of a tool call and the driver's, together.
  test "Claude reads the engine's answer to a tool it calls in the turn that called it", ctx do
    message = %{
      "jsonrpc" => "2.0",
      "id" => 3,
      "method" => "tools/call",
      "params" => %{"name" => "list_sessions", "arguments" => %{}}
    }

    ask = %{"subtype" => "mcp_message", "server_name" => "fermix_sessions", "message" => message}

    steps = [
      :handshake,
      :started,
      {:frame, %{"type" => "control_request", "request_id" => "m-1", "request" => ask}},
      {:read, "answers"},
      {:frame, claude_result()},
      {:read, "next"}
    ]

    id = start(ctx, "claude", steps, "Who else works?", %{session_tools: true})["task_id"]
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert [%{"response" => %{"request_id" => "m-1", "response" => said}}] = lines(ctx, "answers")
    assert %{"mcp_response" => %{"id" => 3, "result" => %{"content" => [text]} = result}} = said
    refute result["isError"]
    assert Jason.decode!(text["text"]) == %{"sessions" => []}
  end

  # Codex keeps what it was opened with for as long as it runs, so the key it
  # got with its first turn is the one its next turn calls with.
  test "Codex calls the engine with one key through every turn of its process", ctx do
    start_supervised!({SessionDoor, name: nil, registry: ctx.s.opts[:registry]})
    assert SessionDoor.open(registry: ctx.s.opts[:registry])
    over = Path.join(ctx.project, "over")
    {_out, 0} = System.cmd("mkfifo", [over])

    steps = [
      :handshake,
      :started,
      {:frame, done("turn-A")},
      {:read, "next"},
      {:frame, %{"id" => 5, "result" => %{"turn" => %{"id" => "turn-B"}}}},
      {:gate, "over"},
      {:frame, done("turn-B")},
      {:read, "end"}
    ]

    id = start(ctx, "codex", steps, "Who else works?", %{session_tools: true})["task_id"]
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    {pid, _} = owner(ctx, id)
    assert %{rest: {:idle, _}} = :sys.get_state(pid)

    assert [%{"params" => %{"config" => config}}] = lines(ctx, "sessions")
    assert %{"mcp_servers.fermix_sessions" => %{"url" => url, "http_headers" => key}} = config
    ask = %{jsonrpc: "2.0", id: 1, method: "tools/call", params: %{name: "list_sessions"}}

    call = fn ->
      assert %{status: 200, body: body} = Req.post!(url, json: ask, headers: key, retry: false)
      body["result"]
    end

    assert %{"isError" => true} = call.()
    assert_receive {:coding_activity, _, ^id, :running}

    fields = %{
      "intent" => "continue",
      "task_id" => id,
      "text" => "And now",
      "expected_rev" => detail(ctx, id)["revision"]
    }

    assert {:ok, _} = turn(ctx, "codex", steps, fields)
    assert_receive {:coding_activity, _, ^id, :running}, 15_000
    assert %{"isError" => false} = call.()
    CodingDriver.open_gate(over)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert [_one_launch] = lines(ctx, "sessions")
  end

  defp steer(ctx, receipt, text) do
    rev = detail(ctx, receipt["task_id"])["revision"]

    Service.call(
      ctx.s,
      request(ctx.s, "steer", %{
        "task_id" => receipt["task_id"],
        "turn_id" => receipt["turn_id"],
        "expected_rev" => rev,
        "text" => text
      })
    )
  end

  test "a steer Codex refuses as its turn ends leaves the turn to its own outcome", ctx do
    ask = %{
      "id" => 7,
      "method" => "item/commandExecution/requestApproval",
      "params" => %{"threadId" => "thread-A", "turnId" => "turn-A", "command" => "make"}
    }

    refused = %{"id" => 5, "error" => %{"code" => -32_600, "message" => "no active turn"}}
    done = %{"turn" => %{"id" => "turn-A", "status" => "completed"}}

    steps = [
      :handshake,
      :started,
      {:frame, ask},
      {:read, "answers"},
      {:frame, codex("serverRequest/resolved", %{"requestId" => 7})},
      {:read, "steers"},
      {:frame, refused},
      {:frame, codex("turn/completed", done)}
    ]

    receipt = start(ctx, "codex", steps)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:ok, %{"accepted" => true}} = answer(ctx, receipt, "allow_once")
    assert_receive {:coding_activity, _, ^id, :resolved}, 15_000
    assert {:error, :steering_unavailable} = steer(ctx, receipt, "Also check the log")
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert %{"last_result" => "completed", "failure" => nil} = detail(ctx, id)
    assert [%{"id" => 5, "method" => "turn/steer"}] = lines(ctx, "steers")
  end

  defp live_items(ctx, id) do
    live = request(ctx.s, "live", %{"task_id" => id, "after_seq" => 0})
    assert {:ok, %{"items" => items}} = Service.call(ctx.s, live)
    Enum.filter(items, &(&1["kind"] == "user"))
  end

  # A running Codex turn whose one approval is answered, so its native turn
  # has started, then answers the steer it reads with `reply`.
  defp steered(ctx, reply, text \\ "Also check the log") do
    ask = %{
      "id" => 7,
      "method" => "item/commandExecution/requestApproval",
      "params" => %{"threadId" => "thread-A", "turnId" => "turn-A", "command" => "make"}
    }

    steps = [
      :handshake,
      :started,
      {:frame, ask},
      {:read, "answers"},
      {:frame, codex("serverRequest/resolved", %{"requestId" => 7})},
      {:read, "steers"},
      {:frame, reply},
      {:read, "rest"}
    ]

    receipt = start(ctx, "codex", steps)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:ok, %{"accepted" => true}} = answer(ctx, receipt, "allow_once")
    assert_receive {:coding_activity, _, ^id, :resolved}, 15_000
    {receipt, steer(ctx, receipt, text)}
  end

  defp stop(ctx, receipt) do
    id = receipt["task_id"]

    stop =
      request(ctx.s, "cancel", %{
        "task_id" => id,
        "turn_id" => receipt["turn_id"],
        "expected_rev" => detail(ctx, id)["revision"]
      })

    assert {:ok, %{"status" => "stopping"}} = Service.call(ctx.s, stop)
    assert_receive {:coding_activity, _, ^id, :interrupted}, 15_000
  end

  test "a steer is shown as the owner's words only once Codex takes it", ctx do
    taken = %{"id" => 5, "result" => %{"turnId" => "turn-A"}}
    assert {receipt, {:ok, %{"accepted" => true}}} = steered(ctx, taken)

    assert [%{"text" => "Check the totals"}, %{"text" => "Also check the log"} = said] =
             live_items(ctx, receipt["task_id"])

    # Codex names the message only later, on an item of its own, so the
    # steer comes live without an ID and history's item replaces it.
    said = said |> Jason.encode!() |> Jason.decode!()
    refute Map.has_key?(said, "item_id")
    assert WireSchema.errors(said, WireSchema.ref("coding_live_item"), @schema) == []
    stop(ctx, receipt)
  end

  test "a long steer comes whole in the live view, as history gives it", ctx do
    taken = %{"id" => 5, "result" => %{"turnId" => "turn-A"}}
    long = String.duplicate("é", 5_000)
    assert {receipt, {:ok, %{"accepted" => true}}} = steered(ctx, taken, long)
    assert [_message, %{"text" => ^long} = shown] = live_items(ctx, receipt["task_id"])
    assert Items.message(long, []).text == long
    refute Map.has_key?(shown, "truncated")
    stop(ctx, receipt)
  end

  test "a reply of a quarter million bytes reaches the live view whole, through its worker",
       ctx do
    text = String.duplicate("a", 262_144)
    said = %{"type" => "agentMessage", "id" => "m1", "text" => CodingDriver.fill()}

    ask = %{
      "id" => 7,
      "method" => "item/commandExecution/requestApproval",
      "params" => %{"threadId" => "thread-A", "turnId" => "turn-A", "command" => "make"}
    }

    steps = [
      :handshake,
      :started,
      {:long, codex("item/completed", %{"turnId" => "turn-A", "item" => said}), byte_size(text)},
      {:frame, ask},
      {:read, "rest"}
    ]

    receipt = start(ctx, "codex", steps)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    live = request(ctx.s, "live", %{"task_id" => id, "after_seq" => 0})
    assert {:ok, %{"items" => items}} = Service.call(ctx.s, live)
    assert [%{"text" => ^text} = reply] = Enum.filter(items, &(&1["kind"] == "reply"))
    refute Map.has_key?(reply, "truncated")
    stop(ctx, receipt)
  end

  test "a running turn sends a reader far behind only what came since its last view", ctx do
    write = &codex("item/agentMessage/delta", %{"itemId" => "m1", "delta" => &1})
    words = for n <- 1..200, do: "word#{n} "
    {first, second} = Enum.split(words, 100)

    ask = fn n ->
      params = %{"threadId" => "thread-A", "turnId" => "turn-A", "command" => "make part#{n}"}
      %{"id" => n, "method" => "item/commandExecution/requestApproval", "params" => params}
    end

    steps =
      [:handshake, :started] ++
        Enum.map(first, &{:frame, write.(&1)}) ++
        [{:frame, ask.(7)}, {:read, "answers"}] ++
        [{:frame, codex("serverRequest/resolved", %{"requestId" => 7})}] ++
        Enum.map(second, &{:frame, write.(&1)}) ++ [{:frame, ask.(8)}, {:read, "rest"}]

    receipt = start(ctx, "codex", steps)
    id = receipt["task_id"]
    view = &Service.call(ctx.s, request(ctx.s, "live", %{"task_id" => id, "after_seq" => &1}))
    reply = fn view -> Enum.filter(view["items"], &(&1["kind"] == "reply")) end

    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:ok, %{"seq" => seq} = view_1} = view.(0)
    assert [%{"text" => held}] = reply.(view_1)
    assert held == Enum.join(first)
    assert {:ok, %{"accepted" => true}} = answer(ctx, receipt, "allow_once")
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    # Another connection of the same app reads the reply in between.
    anew = %{ctx.s | stream: "another-connection"}
    all = request(anew, "live", %{"task_id" => id, "after_seq" => 0})
    assert {:ok, view_all} = Service.call(anew, all)
    assert [%{"text" => whole}] = reply.(view_all)
    assert whole == Enum.join(words)
    assert {:ok, view_2} = view.(seq)
    assert [%{"text" => rest, "text_offset" => at}] = reply.(view_2)
    assert {at, rest} == {byte_size(held), Enum.join(second)}
    stop(ctx, receipt)
  end

  test "a steer Codex refuses while its turn runs is refused and never shown", ctx do
    refused = %{"id" => 5, "error" => %{"code" => -32_600, "message" => "turn mismatch"}}
    assert {receipt, {:error, :steering_unavailable}} = steered(ctx, refused)
    assert [%{"text" => "Check the totals"}] = live_items(ctx, receipt["task_id"])
    stop(ctx, receipt)
  end

  test "a steer still unanswered when the turn ends is refused, never shown", ctx do
    done = codex("turn/completed", %{"turn" => %{"id" => "turn-A", "status" => "completed"}})
    assert {receipt, {:error, :steering_unavailable}} = steered(ctx, done)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert %{"last_result" => "completed", "failure" => nil} = detail(ctx, id)
  end

  # Sends a turn whose CLI is `steps`, or the steps a function of the
  # checkout makes, with the request fields `fields`.
  defp turn(ctx, agent, steps, fields) do
    prepare = fn task, req, opts ->
      steps = if is_function(steps, 1), do: steps.(task.cwd), else: steps
      CodingDriver.provider(agent, steps).(task, req, opts)
    end

    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, prepare)}
    Service.call(s, request(s, "turn", Map.put_new(fields, "text", "Check the totals")))
  end

  # Codex opening native thread `thread` in `cwd`, starting its turn and
  # taking the name the new thread sends beside it.
  defp opening(thread, cwd) do
    opened = %{
      "thread" => %{"id" => thread},
      "cwd" => cwd,
      "approvalPolicy" => "on-request",
      "approvalsReviewer" => "user",
      "sandbox" => %{"type" => "workspaceWrite"},
      "model" => "fixture-model",
      "modelProvider" => "openai"
    }

    [
      {:read, "init"},
      {:frame, %{"id" => 1, "result" => %{"userAgent" => "fermix/0.180.0"}}},
      {:read, "initialized"},
      {:read, "sessions"},
      {:frame, %{"id" => 2, "result" => opened}},
      {:read, "sent"},
      {:read, "renamed"},
      {:frame, %{"id" => 3, "result" => %{"turn" => %{"id" => "turn-A"}}}},
      {:frame, %{"id" => 4, "result" => %{}}}
    ]
  end

  # A session of its own native thread that then runs `steps`.
  defp session(thread, steps), do: fn cwd -> opening(thread, cwd) ++ steps end

  defp new_turn(ctx, steps, folder) do
    fields = %{
      "intent" => "start",
      "agent" => "codex",
      "folder_id" => folder,
      "expected_rev" => 0
    }

    turn(ctx, "codex", steps, fields)
  end

  # Grants a new folder named `name` beside the checkout.
  defp folder(ctx, name) do
    File.mkdir_p!(Path.join(Path.dirname(ctx.project), name))
    assert {:ok, %{"folders" => folders}} = Service.call(ctx.s, request(ctx.s, "folders"))
    %{"folder_id" => id, "revision" => rev} = Enum.find(folders, &(&1["name"] == name))
    grant = request(ctx.s, "grant", %{"folder_id" => id, "expected_rev" => rev})
    assert {:ok, _} = Service.call(ctx.s, grant)
    id
  end

  defp owner(ctx, id) do
    s = ctx.s
    assert [entry] = Registry.lookup(s.opts[:active], {s.home, s.executor_id, s.owner, id})
    entry
  end

  defp done(turn, thread \\ "thread-A") do
    params = %{"threadId" => thread, "turn" => %{"id" => turn, "status" => "completed"}}
    %{"method" => "turn/completed", "params" => params}
  end

  # A Codex turn that leaves nothing running, after which the CLI waits.
  defp resident, do: [:handshake, :started, {:frame, done("turn-A")}, {:read, "next"}]

  # A retained session on the checkout; returns its task and live owner.
  defp retained(ctx, steps, agent \\ "codex") do
    id = start(ctx, agent, steps)["task_id"]
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    {pid, _} = owner(ctx, id)
    assert %{rest: {:idle, _}} = :sys.get_state(pid)
    assert {^pid, {:idle, _}} = owner(ctx, id)
    {id, pid}
  end

  test "a finished Codex turn stays loaded, and the next Send reuses its process and slot", ctx do
    steps = [
      :handshake,
      :started,
      {:frame, done("turn-A")},
      {:read, "next"},
      {:frame, %{"id" => 5, "result" => %{"turn" => %{"id" => "turn-B"}}}},
      {:frame, done("turn-B")},
      {:read, "end"}
    ]

    {id, pid} = retained(ctx, steps)
    refute Live.active?(ctx.s, id)

    assert %{"holder" => "idle", "activity" => "idle", "last_result" => "completed"} =
             detail(ctx, id)

    %{stream: %{pgid: pgid}, r: %{turn_id: first}} = :sys.get_state(pid)

    fields = %{
      "intent" => "continue",
      "task_id" => id,
      "text" => "And the tax",
      "expected_rev" => detail(ctx, id)["revision"]
    }

    assert {:ok, %{"turn_id" => second}} = turn(ctx, "codex", steps, fields)
    assert second != first
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    # The owner publishes the outcome before it takes its idle value: sync on it first.
    assert %{stream: %{pgid: ^pgid}, rest: {:idle, _}} = :sys.get_state(pid)
    assert {^pid, {:idle, _}} = owner(ctx, id)
    assert [_one_launch] = lines(ctx, "sessions")
    assert [%{"id" => 5, "method" => "turn/start"} = sent] = lines(ctx, "next")
    assert Jason.encode!(sent) =~ "And the tax"
  end

  # What is held of the owner's plan: 40 of 100 of its week. The harness was asked for it once, and
  # the test hears of each question. The turns here are of an app that draws none of it.
  defp planned(ctx, agent, account \\ "userA") do
    test = self()
    limit = %{minutes: 10_080, model: nil, used: 40, opens_at: 1_804_150_800, mark: :ok}

    ask = fn vendor, _opts ->
      send(test, {:asked_plan, vendor})
      {:ok, [limit]}
    end

    ctx = put_in(ctx.s.opts[:ask_usage], ask)

    found = %{ready: true, state: :ready, billing: :subscription, account_id: account}
    assert {^found, held} = UsageCheck.beside(plan_key(ctx, agent), [], ctx.s, fn -> found end)
    assert_received {:asked_plan, ^agent}
    assert_received {:coding_usage, _, ^agent, %{limits: [%{used: 40}]}}
    {ctx, held}
  end

  defp plan_key(ctx, agent), do: {ctx.s.home, ctx.s.owner, agent}

  # What each says of its week in a turn.
  defp plan_note("claude", used) do
    week = %{"utilization" => used / 100, "status" => "allowed", "resetsAt" => 1_804_150_800}
    info = %{"status" => "allowed", "unifiedWindows" => %{"seven_day" => week}}
    claude(%{"type" => "rate_limit_event", "rate_limit_info" => info})
  end

  defp plan_note("codex", used) do
    week = %{"usedPercent" => used, "windowDurationMins" => 10_080, "resetsAt" => 1_804_150_800}
    meter = %{"limitId" => "codex", "limitName" => nil, "primary" => week, "secondary" => nil}
    %{"method" => "account/rateLimits/updated", "params" => %{"rateLimits" => meter}}
  end

  defp ended("claude"), do: claude_result()
  defp ended("codex"), do: done("turn-A")

  # The time is the held answer's own, which was the last whole one.
  test "a turn's own word on the plan changes what is held, tells it once and asks nothing",
       ctx do
    for agent <- ~w(claude codex) do
      {ctx, %{read_at: read}} = planned(ctx, agent)
      note = {:frame, plan_note(agent, 81)}
      steps = [:handshake, :started, note, note, {:frame, ended(agent)}, {:read, "next"}]
      {_id, pid} = retained(ctx, steps, agent)

      assert_receive {:coding_usage, _, ^agent, told}
      assert %{read_at: ^read, limits: [%{used: 81, mark: :close, length: "Week"}]} = told
      # The turn's own process had passed both on before it rested.
      _rested = :sys.get_state(pid)
      assert %{held: held} = :sys.get_state(ctx.s.opts[:usage_check])
      assert %{usage: %{read_at: ^read}} = held[plan_key(ctx, agent)]
      refute_received {:coding_usage, _, _, _}
      refute_received {:asked_plan, _}
    end
  end

  test "a turn of another account than the held plan's leaves it as it is", ctx do
    {ctx, held} = planned(ctx, "claude", "userB")
    note = {:frame, plan_note("claude", 81)}
    steps = [:handshake, :started, note, {:frame, claude_result()}, {:read, "next"}]
    {_id, pid} = retained(ctx, steps, "claude")
    _rested = :sys.get_state(pid)
    plans = :sys.get_state(ctx.s.opts[:usage_check]).held
    assert plans[plan_key(ctx, "claude")].usage == held
    refute_received {:coding_usage, _, _, _}
    refute_received {:asked_plan, _}
  end

  test "a turn that is being stopped still says what it used of the plan", ctx do
    {ctx, _held} = planned(ctx, "codex")

    over = put_in(done("turn-A"), ["params", "turn", "status"], "interrupted")

    steps = [
      :handshake,
      :started,
      {:frame, plan_note("codex", 80)},
      {:read, "stop"},
      {:frame, plan_note("codex", 81)},
      {:frame, over}
    ]

    receipt = start(ctx, "codex", steps)
    id = receipt["task_id"]
    # Codex's own turn has begun by its first word on the plan: only then has a stop its name.
    assert_receive {:coding_usage, _, "codex", %{limits: [%{used: 80}]}}, 15_000
    assert_received {:coding_activity, _, ^id, :running}
    stop(ctx, receipt)
    assert_receive {:coding_usage, _, "codex", %{limits: [%{used: 81}]}}, 15_000
  end

  # A number that moved is no work of the session's, which stays loaded for the next Send and no
  # longer than it would have.
  test "a word on the plan leaves a kept session at rest", ctx do
    {ctx, _held} = planned(ctx, "codex")
    gate = Path.join(ctx.project, "gate")
    {_out, 0} = System.cmd("mkfifo", [gate])
    said = [{:gate, "gate"}, {:frame, plan_note("codex", 81)}, {:read, "next"}]
    {_id, pid} = retained(ctx, [:handshake, :started, {:frame, done("turn-A")} | said])
    %{rest: {:idle, token}} = :sys.get_state(pid)
    opened = CodingDriver.open_gate(gate)
    assert_receive {:coding_usage, _, "codex", %{limits: [%{used: 81}]}}, 15_000
    :ok = File.close(opened)
    assert %{rest: {:idle, ^token}} = :sys.get_state(pid)
    refute_received {:asked_plan, _}
  end

  test "a new Claude session asks Claude Code for its title, and shows its prompt's until then",
       ctx do
    steps = [:handshake, :started, {:frame, claude_result()}, {:read, "next"}]
    {id, _pid} = retained(ctx, steps, "claude")
    assert [%{"type" => "user"}] = lines(ctx, "sent")
    assert [%{"type" => "control_request", "request" => asked}] = lines(ctx, "renamed")

    assert asked == %{
             "subtype" => "generate_session_title",
             "description" => "Check the totals",
             "persist" => true
           }

    # Claude Code made none, which is an answer like any other.
    assert %{"title" => "Check the totals", "failure" => nil} = detail(ctx, id)
  end

  # What the log says of turn `turn`'s new name.
  defp said(log, turn),
    do: log |> String.split("\n") |> Enum.filter(&(&1 =~ turn and &1 =~ ~r/name|title/))

  # Tells the test each message its owner takes up.
  defp handled(test, {:in, message}, _state) do
    send(test, {:handled, message})
    test
  end

  defp handled(test, _event, _state), do: test

  # The next Send to Claude task `id`. The script answers no `claude agents`,
  # so the claim that names a session's holder is left out.
  defp again(ctx, id, steps) do
    prepare = scripted(ctx, "claude", steps, %{resume_claim: false})
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, prepare)}
    rev = detail(ctx, id)["revision"]
    fields = %{"intent" => "continue", "task_id" => id, "text" => "And the tax"}
    Service.call(s, request(s, "turn", Map.put(fields, "expected_rev", rev)))
  end

  test "a kept Claude session's next turn starts its view with its own message, named as history will",
       ctx do
    steps = [
      :handshake,
      :started,
      {:frame, claude_result()},
      {:read, "next"},
      {:frame, claude_opened(ctx)},
      {:read, "stop"}
    ]

    {id, _pid} = retained(ctx, steps, "claude")
    key = {:index, ctx.s.home, ctx.s.owner}
    {:ok, _} = Registry.register(ctx.s.opts[:registry], key, ctx.s.client)
    assert {:ok, receipt} = again(ctx, id, steps)
    assert_receive {:coding_progress, _, ^id, _}, 15_000
    # History names a turn after the row Claude Code was sent.
    assert [%{"type" => "user"} = sent] = lines(ctx, "next")
    turn = Segments.reference(id, sent["uuid"])
    assert [%{"text" => "And the tax", "turn_ref" => ^turn}] = live_items(ctx, id)

    # The turn ended once it had refused the messages of other Claude Code
    # sessions, and the next one takes them again.
    assert inbound(ctx) == ~w(refuse refuse accept)
    stop(ctx, receipt)
  end

  # What the CLI was told of other sessions' messages, in order.
  defp inbound(ctx),
    do: for(l <- lines(ctx, "settings"), do: l["request"]["settings"]["crossSessionInbound"])

  test "a message another Claude session sent as a turn ended is answered in it, and it rests after",
       ctx do
    uuid = "90000000-0000-4000-8000-0000000000d1"
    waiting = %{"type" => "command_lifecycle", "command_uuid" => uuid, "state" => "started"}

    read = %{
      "type" => "user",
      "uuid" => uuid,
      "isReplay" => true,
      "origin" => %{"kind" => "peer", "name" => "Orchard", "body" => "Pears?"},
      "message" => %{"role" => "user", "content" => "wrapped"}
    }

    steps = [
      :handshake,
      :started,
      {:frame, claude_result()},
      {:settings, 1},
      {:frame, claude(waiting)},
      {:settings, 1},
      {:frame, claude_opened(ctx)},
      {:frame, claude(read)},
      claude_said("reply-2", "Two crates."),
      {:frame, claude_result()},
      {:read, "next"},
      {:frame, claude_opened(ctx)},
      {:read, "stop"}
    ]

    {id, pid} = retained(ctx, steps, "claude")
    # One end, after the answer, and the turn history will show it in.
    refute_received {:coding_activity, _, ^id, :completed}
    assert %{turn_ref: turn} = :sys.get_state(pid)
    assert turn == Segments.reference(id, uuid)
    assert inbound(ctx) == ~w(refuse refuse accept refuse refuse)

    # The session it left loaded takes the next Send: its transcript ends in
    # the turn the engine knows it by.
    assert {:ok, receipt} = again(ctx, id, steps)
    assert {^pid, _} = owner(ctx, id)
    stop(ctx, receipt)
  end

  test "a Claude session whose CLI ends right after its result completed its turn", ctx do
    id = start(ctx, "claude", [:handshake, :started, {:frame, claude_result()}, {:exit, 3}])
    id = id["task_id"]
    assert_receive {:coding_activity, _, ^id, status} when status in [:completed, :failed], 15_000
    assert status == :completed
    assert %{"last_result" => "completed", "failure" => nil} = detail(ctx, id)
  end

  # A Claude turn that runs, whose CLI says when it takes a message.
  defp told(rest) do
    [:handshake, :started, {:lifecycle, "started"}, {:frame, make_asked(1)}, {:read, "answers"}] ++
      [{:read, "steers"} | rest]
  end

  defp claude_said(uuid, text) do
    {:frame,
     claude(%{
       "type" => "assistant",
       "uuid" => uuid,
       "message" => %{"content" => [%{"type" => "text", "text" => text}]}
     })}
  end

  defp steered_claude(ctx, rest) do
    receipt = start(ctx, "claude", told(rest))
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:ok, %{"accepted" => true}} = answer(ctx, receipt, "allow_once")
    assert_receive {:coding_activity, _, ^id, :resolved}, 15_000
    {receipt, steer(ctx, receipt, "Also check the log")}
  end

  test "a running Claude turn takes a steer once the agent has it, in the turn that runs", ctx do
    rest = [{:lifecycle, "started"}, {:read, "rest"}]
    assert {receipt, {:ok, %{"accepted" => true}}} = steered_claude(ctx, rest)
    assert [%{"text" => "Check the totals"} = first, steer] = live_items(ctx, receipt["task_id"])
    assert %{"text" => "Also check the log", "turn_ref" => turn} = steer
    assert turn == first["turn_ref"]
    assert [%{"type" => "user", "origin" => %{"kind" => "human"}}] = lines(ctx, "steers")
    stop(ctx, receipt)
  end

  test "a Claude turn that ends before it reads a steer goes on with it, and stays loaded after",
       ctx do
    rest = [
      {:frame, Map.put(claude_result(), "queued_turn_count", 1)},
      {:lifecycle, "started"},
      {:frame, claude_opened(ctx)},
      claude_said("reply-2", "The log is clean."),
      {:frame, claude_result()},
      {:read, "next"},
      {:frame, claude_opened(ctx)},
      {:read, "stop"}
    ]

    assert {receipt, {:ok, %{"accepted" => true}}} = steered_claude(ctx, rest)
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    {pid, _} = owner(ctx, id)
    assert %{rest: {:idle, _}} = :sys.get_state(pid)

    # The steer opened the turn history will show it and its answer in, and
    # the ledger's newest turn is the transcript's.
    assert [%{"uuid" => uuid}] = lines(ctx, "steers")
    assert %{turn_ref: turn} = :sys.get_state(pid)
    assert turn == Segments.reference(id, uuid)

    assert {:ok, receipt} = again(ctx, id, told(rest))
    # The next Send reached the process that is loaded.
    assert {^pid, _} = owner(ctx, id)
    stop(ctx, receipt)
  end

  # Claude Code lets a terminal resume a session Fermix keeps loaded, and
  # what that terminal does reaches only the transcript.
  test "a kept Claude session another app ran a turn in is loaded afresh for the next Send",
       ctx do
    steps = [
      :handshake,
      :started,
      {:frame, claude_result()},
      {:read, "next"},
      {:frame, claude_opened(ctx)},
      {:frame, claude_result()},
      {:read, "end"}
    ]

    {id, pid} = retained(ctx, steps, "claude")
    ref = Process.monitor(pid)
    [asked] = ctx.history |> File.read!() |> String.split("\n", trim: true)
    terminal = asked |> Jason.decode!() |> Map.put("uuid", "terminal-1") |> Jason.encode!()
    File.write!(ctx.history, terminal <> "\n", [:append])

    assert {:ok, _} = again(ctx, id, steps)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    refute File.exists?(Path.join(ctx.project, "next"))
    assert [_first, %{"type" => "user"} = sent] = lines(ctx, "sent")
    assert Jason.encode!(sent) =~ "And the tax"
  end

  test "a kept Claude session another process works in is asked to unload, never for its own",
       ctx do
    steps = [:handshake, :started, {:frame, claude_result()}, {:read, "next"}]
    {_id, pid} = retained(ctx, steps, "claude")
    ref = Process.monitor(pid)
    %{stream: %{pgid: own}} = :sys.get_state(pid)
    registry = ctx.s.opts[:registry]
    assert :ok = Live.yield(registry, "claude", [{@session, own}, {"another", own + 1}])
    assert %{rest: {:idle, _}} = :sys.get_state(pid)
    assert :ok = Live.yield(registry, "claude", [{@session, own + 1}])
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000
  end

  test "a title Claude Code is still making leaves the session loaded, and is taken in a later turn",
       ctx do
    steps = [
      :handshake,
      {:started, :unanswered},
      {:frame, claude_result()},
      {:read, "next"},
      {:frame, claude_opened(ctx)},
      {:named, :accepted},
      {:frame, claude_result()},
      {:read, "end"}
    ]

    {id, pid} = retained(ctx, steps, "claude")
    assert [_asked] = lines(ctx, "renamed")
    assert {:ok, _} = again(ctx, id, steps)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    # The owner publishes the outcome before it takes its idle value: sync on it first.
    assert %{rest: {:idle, _}} = :sys.get_state(pid)
    # The second Send reached the first one's process.
    assert [%{"type" => "user"} = sent] = lines(ctx, "next")
    assert Jason.encode!(sent) =~ "And the tax"
    assert %{"title" => "Check the totals", "failure" => nil} = detail(ctx, id)
  end

  test "a title Claude Code refuses between turns is logged once, and the session stays loaded",
       ctx do
    # The refusal waits at a gate the test opens once the session rests.
    gate = Path.join(ctx.project, "gate")
    {_out, 0} = System.cmd("mkfifo", [gate])

    steps = [
      :handshake,
      {:started, :unanswered},
      {:frame, claude_result()},
      {:settings, 2},
      {:gate, "gate"},
      {:named, :refused},
      {:read, "next"},
      {:frame, claude_opened(ctx)},
      {:frame, claude_result()},
      {:read, "end"}
    ]

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        {id, pid} = retained(ctx, steps, "claude")
        %{r: %{turn_id: turn}, stream: %{ref: ref}} = :sys.get_state(pid)
        :ok = :sys.install(pid, {&handled/3, self()})
        opened = CodingDriver.open_gate(gate)
        assert_receive {:handled, {:command_host_data, ^ref, _refusal}}, 15_000
        :ok = File.close(opened)
        assert %{rest: {:idle, _}} = :sys.get_state(pid)
        assert {:ok, _} = again(ctx, id, steps)
        assert_receive {:coding_activity, _, ^id, :completed}, 15_000
        assert {^pid, _} = owner(ctx, id)
        send(self(), {:turn, turn})
      end)

    assert_received {:turn, turn}
    assert [%{"type" => "user"}] = lines(ctx, "next")
    assert [line] = said(log, turn)
    assert line =~ "[warning]" and line =~ "claude" and line =~ "title_refused"
    refute line =~ "invented refusal"
  end

  test "a title Claude Code refuses while its turn runs is logged once, and the turn runs on",
       ctx do
    steps = [:handshake, {:started, :refused}, {:frame, claude_result()}, {:read, "rest"}]

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        {_id, pid} = retained(ctx, steps, "claude")
        send(self(), {:turn, :sys.get_state(pid).r.turn_id})
      end)

    assert_received {:turn, turn}
    assert [line] = said(log, turn)
    assert line =~ "[warning]" and line =~ "claude" and line =~ "title_refused"
    refute line =~ "invented refusal"
  end

  test "a new Codex thread takes its prompt's title as its name beside its first turn", ctx do
    {_id, _pid} = retained(ctx, resident())
    params = %{"threadId" => "thread-A", "name" => "Check the totals"}

    assert [%{"id" => 4, "method" => "thread/name/set", "params" => ^params}] =
             lines(ctx, "renamed")
  end

  test "a new Codex thread's name shows no secret its prompt holds", ctx do
    prompt = "export GITHUB_TOKEN=ghp_#{String.duplicate("Zq7", 12)} then deploy"
    id = start(ctx, "codex", resident(), prompt)["task_id"]
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    name = "export [REDACTED:env] then deploy"
    assert %{"title" => ^name} = detail(ctx, id)
    assert [%{"params" => %{"name" => ^name}}] = lines(ctx, "renamed")
  end

  test "a new Codex thread's turn never waits for its name, and an unanswered one is said once",
       ctx do
    steps = [
      :handshake,
      {:started, :unanswered},
      {:frame, done("turn-A")},
      {:read, "rest"}
    ]

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        receipt = start(ctx, "codex", steps)
        id = receipt["task_id"]
        assert_receive {:coding_activity, _, ^id, :completed}, 15_000
        send(self(), {:turn, id, receipt["turn_id"]})
      end)

    assert_received {:turn, id, turn}
    assert %{"last_result" => "completed", "failure" => nil} = detail(ctx, id)
    assert [_name] = lines(ctx, "renamed")
    # The session is not kept loaded, and the log says why.
    assert [line] = said(log, turn)
    assert line =~ "[warning]" and line =~ "codex" and line =~ "not answered"
  end

  test "a name Codex refuses is logged once, and the turn runs on to its end", ctx do
    steps = [:handshake, {:started, :refused}, {:frame, done("turn-A")}, {:read, "rest"}]

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        receipt = start(ctx, "codex", steps)
        id = receipt["task_id"]
        assert_receive {:coding_activity, _, ^id, :completed}, 15_000
        send(self(), {:turn, receipt["turn_id"]})
      end)

    assert_received {:turn, turn}
    assert [line] = said(log, turn)
    assert line =~ "[warning]" and line =~ "codex" and line =~ "rename_refused"
    refute line =~ "invented refusal"
  end

  test "a prompt with nothing to show names no session, and leaves the next request ID free",
       ctx do
    steps = [
      :handshake,
      :started,
      {:frame, done("turn-A")},
      {:read, "next"},
      {:frame, %{"id" => 4, "result" => %{"turn" => %{"id" => "turn-B"}}}},
      {:frame, done("turn-B")},
      {:read, "end"}
    ]

    id = start(ctx, "codex", steps, "\u200B")["task_id"]
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert %{"title" => "New session"} = detail(ctx, id)

    fields = %{
      "intent" => "continue",
      "task_id" => id,
      "text" => "And the tax",
      "expected_rev" => detail(ctx, id)["revision"]
    }

    assert {:ok, _} = turn(ctx, "codex", steps, fields)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert [%{"id" => 4, "method" => "turn/start"}] = lines(ctx, "next")
    refute File.exists?(Path.join(ctx.project, "renamed"))
  end

  test "a Send with choices the kept session was not loaded with unloads it and loads afresh",
       ctx do
    {id, pid} = retained(ctx, resident())
    ref = Process.monitor(pid)
    prepare = CodingDriver.provider("codex", resident(), %{effort: "high"})
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, prepare)}

    fields = %{
      "intent" => "continue",
      "task_id" => id,
      "text" => "Again, carefully",
      "expected_rev" => detail(ctx, id)["revision"]
    }

    assert {:ok, _} = Service.call(s, request(s, "turn", fields))
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert [_, _] = lines(ctx, "sessions")
  end

  test "a Send after the CLI signs in to another account unloads the kept session and loads afresh",
       ctx do
    {id, pid} = retained(ctx, resident())
    ref = Process.monitor(pid)
    other = fn v, _ -> %{vendor: v, account_id: "userB", ready: true, state: :ready} end
    prepare = CodingDriver.provider("codex", resident())
    s = %{ctx.s | opts: Keyword.merge(ctx.s.opts, check: other, prepare: prepare)}

    fields = %{
      "intent" => "continue",
      "task_id" => id,
      "text" => "Again, as the other account",
      "expected_rev" => detail(ctx, id)["revision"]
    }

    assert {:ok, _} = Service.call(s, request(s, "turn", fields))
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert [_, _] = lines(ctx, "sessions")
  end

  test "a Codex sign-in is asked for once, by an explicit check always, and a switch reloads the kept session",
       ctx do
    sign_in = start_supervised!({Agent, fn -> {1, "userA"} end}, id: :sign_in)
    test = self()

    check = fn v, _ ->
      send(test, {:asked, v})
      account = Agent.get(sign_in, &elem(&1, 1))
      %{vendor: v, account_id: account, ready: true, state: :ready}
    end

    keeping = [
      account_check: start_supervised!({AccountCheck, name: nil}),
      check: check,
      profile_mark: fn _ -> {{1}, {Agent.get(sign_in, &elem(&1, 0))}, :file} end
    ]

    ctx = %{ctx | s: %{ctx.s | opts: Keyword.merge(ctx.s.opts, keeping)}}
    {id, pid} = retained(ctx, resident())
    assert_received {:asked, "codex"}
    assert {:ok, %{account_id: "userA"}, _} = Options.account(ctx.s, %{agent: "codex"})
    refute_received {:asked, _}

    checked = request(ctx.s, "check", %{"agent" => "codex"})
    assert {:ok, %{"ready" => true}} = Service.call(ctx.s, checked)
    assert_received {:asked, "codex"}

    ref = Process.monitor(pid)
    Agent.update(sign_in, fn _ -> {2, "userB"} end)
    prepare = CodingDriver.provider("codex", resident())
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, prepare)}

    fields = %{
      "intent" => "continue",
      "task_id" => id,
      "text" => "Again, as the other account",
      "expected_rev" => detail(ctx, id)["revision"]
    }

    assert {:ok, _} = Service.call(s, request(s, "turn", fields))
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert [_, _] = lines(ctx, "sessions")
  end

  test "a retained session unloads when its idle time runs out, and only then frees its slot",
       ctx do
    {_id, pid} = retained(ctx, resident())
    %{rest: {:idle, token}} = :sys.get_state(pid)
    send(pid, {:expire, make_ref()})
    assert %{rest: {:idle, ^token}} = :sys.get_state(pid)
    ref = Process.monitor(pid)
    send(pid, {:expire, token})
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000

    # No owner is left that could be displaced: the slot was freed by proof.
    steps = session("thread-B", [{:frame, done("turn-A", "thread-B")}, {:read, "next"}])
    assert {:ok, %{"task_id" => next}} = new_turn(ctx, steps, folder(ctx, "other"))
    assert_receive {:coding_activity, _, ^next, :completed}, 15_000
  end

  test "at the limit a new session displaces the retained one, and never a waiting one", ctx do
    {_id, pid} = retained(ctx, resident())
    ref = Process.monitor(pid)

    ask = %{
      "id" => 7,
      "method" => "item/commandExecution/requestApproval",
      "params" => %{"threadId" => "thread-B", "turnId" => "turn-A", "command" => "make"}
    }

    waiting = session("thread-B", [{:frame, ask}, {:read, "answers"}])
    assert {:ok, %{"task_id" => b}} = new_turn(ctx, waiting, folder(ctx, "other"))
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000
    assert_receive {:coding_activity, _, ^b, :needs_input}, 15_000

    third = session("thread-C", [{:frame, done("turn-A", "thread-C")}, {:read, "next"}])
    assert {:error, :code_capacity_full} = new_turn(ctx, third, folder(ctx, "third"))
    assert {_running, nil} = owner(ctx, b)
  end

  # A second Send at the limit, through a relay that tells the test once
  # the store has served its begin: the kept session is marked releasing by
  # then, and its owner asked to unload.
  defp next_session(ctx) do
    begin? = &match?({:sql, :operation, [{:turn, {:begin, _}}]}, &1)
    relay = start_supervised!({Relay, {ctx.s.store, self(), [{:pass, begin?}]}}, id: :next)
    steps = session("thread-B", [{:frame, done("turn-A", "thread-B")}, {:read, "next"}])
    folder = folder(ctx, "other")
    next = Task.async(fn -> new_turn(%{ctx | s: %{ctx.s | store: relay}}, steps, folder) end)
    assert_receive {:passed, ^relay, _begin}, 15_000
    next
  end

  # A CLI writes to its session as it closes, and a look can read that before
  # the store learns the process is gone.
  test "a kept session's close is on record before its worker is asked to end it", ctx do
    {_id, pid} = retained(ctx, resident())
    %{rest: {:idle, token}, stream: %{ref: ref}} = :sys.get_state(pid)
    begun = fn -> closing(ctx.s.store) end
    assert begun.() == [[nil]]
    test = self()
    :sys.replace_state(pid, &put_in(&1.stream.host, test))
    ended = Process.monitor(pid)
    send(pid, {:expire, token})
    assert_receive {:"$gen_call", from, {:cancel, ^ref}}, 15_000
    assert [[at]] = begun.()
    assert is_integer(at)
    GenServer.reply(from, :ok)
    send(ctx.s.opts[:worker], {:"$gen_call", {pid, make_ref()}, {:cancel, ref}})
    assert_receive {:DOWN, ^ended, :process, ^pid, :normal}, 15_000
  end

  defp closing(store) do
    {:ok, conn} = Sqlite3.open(:sys.get_state(store).path, mode: :readonly)

    try do
      {:ok, query} = Sqlite3.prepare(conn, "SELECT closing_at FROM coding_threads")
      {:ok, rows} = Sqlite3.fetch_all(conn, query)
      :ok = Sqlite3.release(conn, query)
      rows
    after
      :ok = Sqlite3.close(conn)
    end
  end

  test "a Send at the limit waits for a kept session that is already unloading", ctx do
    {_id, pid} = retained(ctx, resident())
    %{rest: {:idle, token}, stream: %{ref: ref}} = :sys.get_state(pid)
    # The owner's cancel comes to this test, standing in for its worker,
    # which passes it on only once the Send waits.
    test = self()
    :sys.replace_state(pid, &put_in(&1.stream.host, test))
    send(pid, {:expire, token})
    assert_receive {:"$gen_call", from, {:cancel, ^ref}}
    GenServer.reply(from, :ok)
    assert %{rest: :unloading} = :sys.get_state(pid)
    next = next_session(ctx)
    send(ctx.s.opts[:worker], {:"$gen_call", {pid, make_ref()}, {:cancel, ref}})
    assert {:ok, %{"task_id" => b}} = Task.await(next, 30_000)
    assert_receive {:coding_activity, _, ^b, :completed}, 15_000
  end

  test "a Send at the limit unloads a session that settled idle and has not rested yet", ctx do
    settle? = &match?({:sql, :operation, [{:turn, {:settle, _, _, :idle}}]}, &1)
    pending? = &match?({:sql, :operation, [{:journal, {:pending, _}}]}, &1)
    rules = [{:after, settle?}, {:hold, pending?}]
    relay = start_supervised!({Relay, {ctx.s.store, self(), rules}})
    # The owner settled its turn idle; it rests only after the outcome it
    # publishes next, which the relay holds.
    id = start(%{ctx | s: %{ctx.s | store: relay}}, "codex", resident())["task_id"]
    assert_receive {:held, ^relay, from, request}, 15_000
    assert {_pid, nil} = owner(ctx, id)
    next = next_session(ctx)
    send(relay, {:deliver, from, request})
    assert {:ok, %{"task_id" => b}} = Task.await(next, 30_000)
    assert_receive {:coding_activity, _, ^b, :completed}, 15_000
  end

  test "revoked access or coding turned off unloads a retained session", ctx do
    {_id, pid} = retained(ctx, resident())
    ref = Process.monitor(pid)
    :ok = Live.revoke(ctx.s.opts[:registry], :all)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000
  end

  test "a sign-out unloads only that profile's retained sessions", ctx do
    {id, pid} = retained(ctx, resident())
    ref = Process.monitor(pid)
    s = ctx.s
    :ok = Live.release(s.opts[:registry], {s.home, s.owner, "claude"})
    assert %{rest: {:idle, _}} = :sys.get_state(pid)
    assert {^pid, {:idle, _}} = owner(ctx, id)
    :ok = Live.release(s.opts[:registry], {s.home, s.owner, "codex"})
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000
  end

  test "a kept session whose follow-up the store took after it stopped waiting unloads, and that turn ends",
       ctx do
    settle? = &match?({:sql, :operation, [{:turn, {:settle, _, _, :idle}}]}, &1)
    begin? = &match?({:sql, :operation, [{:turn, {:begin, _}}]}, &1)
    rules = [{:after, settle?}, {:hold, begin?}]
    relay = start_supervised!({Relay, {ctx.s.store, self(), rules}})
    relayed = %{ctx | s: %{ctx.s | store: relay}}
    {id, pid} = retained(relayed, resident())
    ref = Process.monitor(pid)

    fields = %{
      "intent" => "continue",
      "task_id" => id,
      "text" => "And the tax",
      "expected_rev" => detail(ctx, id)["revision"]
    }

    follow_up = Task.async(fn -> turn(relayed, "codex", resident(), fields) end)
    # The store commits the follow-up's begin after the owner stopped waiting.
    assert_receive {:held, ^relay, from, request}, 15_000
    send(relay, {:time_out, from, request})
    assert {:error, _unanswered} = Task.await(follow_up, 30_000)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000
    assert_receive {:coding_activity, _, ^id, :interrupted}, 15_000
    assert %{"holder" => "idle", "last_result" => "stopped"} = detail(ctx, id)
  end

  @tag :own_worker
  test "a retained session whose owner is lost unconfirmed stays counted until proven gone",
       ctx do
    {_id, pid} = retained(ctx, resident())
    %{r: %{thread_id: thread}, stream: %{pgid: pgid}} = :sys.get_state(pid)
    worker = ctx.s.opts[:worker]
    :ok = :sys.suspend(worker)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    assert {:ok, [[^thread, _, _, ^pgid, "test-boot"]]} =
             MachineStore.operation(:fences, server: ctx.s.store)

    :ok = :sys.resume(worker)
  end

  # Ends the running turn `id` with `result`, as its worker manager delivers it.
  defp worker_exit(ctx, id, result) do
    s = ctx.s
    assert [{live, _}] = Registry.lookup(s.opts[:active], {s.home, s.executor_id, s.owner, id})
    %{stream: %{ref: ref}} = :sys.get_state(live)
    send(live, {:command_host_exit, ref, result})
  end

  test "a failure stored in a word the contract no longer has reaches the app as operation_failed",
       ctx do
    receipt = start(ctx, "claude", [:handshake, :started, {:read, "rest"}])
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :running}, 15_000
    worker_exit(ctx, id, {:error, :input_stalled})
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000

    # A turn an engine recorded before the contract closed its words.
    {:ok, db} = Sqlite3.open(ctx.db)
    sql = "UPDATE coding_turns SET failure='pool_backpressure' WHERE task_id='#{id}'"
    :ok = Sqlite3.execute(db, sql)
    :ok = Sqlite3.close(db)
    details = request(ctx.s, "details", %{"task_id" => id})

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(self(), {:read, detail(ctx, id), Service.call(ctx.s, details)})
      end)

    assert_received {:read, opened, {:ok, %{"turns" => [turn]} = page}}
    said = %{"failure" => "operation_failed"}
    said = Map.put(said, "failure_message", Protocol.failure_message("operation_failed"))
    assert Map.take(opened, ["failure", "failure_message"]) == said
    assert Map.take(turn, ["failure", "failure_message"]) == said
    assert WireSchema.errors(opened, WireSchema.ref("coding_open_result"), @schema) == []
    assert WireSchema.errors(page, WireSchema.ref("coding_details_result"), @schema) == []
    assert log =~ "pool_backpressure"
  end

  test "the worker's own reason for ending a turn reaches the turn's row", ctx do
    receipt = start(ctx, "claude", [:handshake, :started, {:read, "rest"}])
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :running}, 15_000
    worker_exit(ctx, id, {:error, {:subscriber_stalled, 2_097_300}})
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000
    assert %{"last_result" => "failed", "failure" => "subscriber_stalled"} = detail(ctx, id)
  end

  test "a worker's reason the contract has no word for fails the turn operation_failed, and the log names it",
       ctx do
    receipt = start(ctx, "claude", [:handshake, :started, {:read, "rest"}])
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :running}, 15_000

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        worker_exit(ctx, id, {:error, :backpressure})
        assert_receive {:coding_activity, _, ^id, :failed}, 15_000
      end)

    assert %{"last_result" => "failed", "failure" => "operation_failed"} = view = detail(ctx, id)
    assert view["failure_message"] == Protocol.failure_message("operation_failed")
    assert log =~ "backpressure"
  end

  test "a CLI that exits without a result leaves its last words, redacted, in the app and the log",
       ctx do
    words = "error: unknown option '--permission-mode' (key sk-ant-api03-Zq8xVb2LmT4wRy7uNc5Pk1)"
    hidden = "error: unknown option '--permission-mode' (key [REDACTED:openai])"

    {view, log} =
      ExUnit.CaptureLog.with_log(fn ->
        receipt = start(ctx, "claude", [:handshake, :started, {:stderr, words}, {:exit, 3}])
        id = receipt["task_id"]
        assert_receive {:coding_activity, _, ^id, :failed}, 15_000
        assert %{"last_result" => "failed", "failure" => "incomplete_result"} = detail(ctx, id)
        assert detail(ctx, id)["vendor_message"] == hidden

        assert {:ok, %{"turns" => [turn]} = view} =
                 Service.call(ctx.s, request(ctx.s, "details", %{"task_id" => id}))

        assert %{"failure" => "incomplete_result", "vendor_message" => ^hidden} = turn
        inspect({detail(ctx, id), view})
      end)

    assert log =~ "the CLI exited 3 without a result"
    assert log =~ "error: unknown option '--permission-mode'"
    for text <- [view, log], do: refute(text =~ "Zq8xVb2LmT4wRy7uNc5Pk1")
  end

  # What Claude Code says as it stops a version it no longer supports, before it reads
  # anything. No wording is looked for, so another CLI's stop reaches the app alike.
  test "a CLI that must be updated before it runs says so in the app, in its own words", ctx do
    stop = """
    It looks like your version of Claude Code (2.1.40) needs an update.
    A newer version (2.1.90 or higher) is required to continue.

    To update, please run:
        claude update
    """

    receipt = start(ctx, "claude", [{:read, "unanswered"}, {:stderr, stop}, {:exit, 1}])
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000

    assert %{"last_result" => "failed", "failure" => "incomplete_result"} = view = detail(ctx, id)

    assert view["vendor_message"] ==
             "It looks like your version of Claude Code (2.1.40) needs an update. A newer " <>
               "version (2.1.90 or higher) is required to continue. To update, please run: " <>
               "claude update"
  end

  # The real worker is suspended until the row is read: it would prove the
  # process gone, which frees the session.
  @tag :own_worker
  test "a cleanup the worker could not confirm leaves the turn unknown, in its words", ctx do
    receipt = start(ctx, "claude", [:handshake, :started, {:read, "rest"}])
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :running}, 15_000
    :ok = :sys.suspend(ctx.s.opts[:worker])
    worker_exit(ctx, id, {:error, {:cleanup_unconfirmed, :process_group}})
    assert_receive {:coding_activity, _, ^id, :unknown}, 15_000

    assert %{
             "last_result" => "unknown",
             "failure" => "cleanup_unconfirmed",
             "holder" => "unknown"
           } =
             detail(ctx, id)

    :ok = :sys.resume(ctx.s.opts[:worker])
  end

  defp stop_engine(ctx) do
    opts = [registry: ctx.s.opts[:registry], store: ctx.s.store, end_call: fn -> :idle end]
    EngineStop.prepare(opts)
  end

  # The turn waits for an answer, so its native turn has started and takes
  # an interrupt.
  test "an engine that stops first stops its turns, and their sessions can continue", ctx do
    ask = %{
      "id" => 7,
      "method" => "item/commandExecution/requestApproval",
      "params" => %{"threadId" => "thread-A", "turnId" => "turn-A", "command" => "make"}
    }

    interrupted = put_in(done("turn-A"), ["params", "turn", "status"], "interrupted")

    steps = [
      :handshake,
      :started,
      {:frame, ask},
      {:read, "interrupt"},
      {:frame, interrupted},
      {:read, "rest"}
    ]

    id = start(ctx, "codex", steps)["task_id"]
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert :ok = stop_engine(ctx)

    # Settled before the trees go down, and no process left to doubt.
    assert_received {:coding_activity, _, ^id, :interrupted}
    assert [%{"method" => "turn/interrupt"}] = lines(ctx, "interrupt")
    assert {:ok, []} = MachineStore.operation(:fences, server: ctx.s.store)

    assert %{
             "last_result" => "stopped",
             "failure" => "engine_stopped",
             "failure_message" => "Fermix stopped or restarted" <> _,
             "holder" => "idle",
             "pending" => [],
             "restriction" => nil,
             "allowed_actions" => actions
           } = view = detail(ctx, id)

    assert "turn" in actions and "fork" in actions
    assert WireSchema.errors(view, WireSchema.ref("coding_open_result"), @schema) == []
  end

  test "an engine that stops closes a session kept loaded, whose turn stays completed", ctx do
    {id, pid} = retained(ctx, resident())
    assert :ok = stop_engine(ctx)
    refute Process.alive?(pid)
    assert {:ok, []} = MachineStore.operation(:fences, server: ctx.s.store)
    assert %{"last_result" => "completed", "holder" => "idle"} = detail(ctx, id)
  end

  test "a turn the owner is stopping stays the owner's stop when the engine stops too", ctx do
    receipt = start(ctx, "claude", [:handshake, :started, {:read, "interrupt"}, {:read, "rest"}])
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :running}, 15_000

    stop =
      request(ctx.s, "cancel", %{
        "task_id" => id,
        "turn_id" => receipt["turn_id"],
        "expected_rev" => detail(ctx, id)["revision"]
      })

    assert {:ok, %{"status" => "stopping"}} = Service.call(ctx.s, stop)
    assert :ok = stop_engine(ctx)
    assert %{"last_result" => "stopped", "failure" => "owner_stop"} = detail(ctx, id)
  end

  # The running turn `id` with this test standing in for its worker: the
  # owner's cancel comes here, and the real worker, suspended until the test
  # resumes it, cannot confirm the CLI's end behind the test's back. Returns
  # the owner, its stream's ref and its thread.
  defp hosted(ctx, id) do
    {pid, _} = owner(ctx, id)
    test = self()
    :ok = :sys.suspend(ctx.s.opts[:worker])
    :sys.replace_state(pid, &put_in(&1.stream.host, test))
    %{stream: %{ref: ref}, r: %{thread_id: thread}} = :sys.get_state(pid)
    {pid, ref, thread}
  end

  # The agent's own event, as the worker delivers its output.
  defp reports(pid, ref, event),
    do: send(pid, {:command_host_data, ref, Jason.encode!(event) <> "\n"})

  defp fenced?(ctx, thread) do
    {:ok, rows} = MachineStore.operation(:fences, server: ctx.s.store)
    Enum.any?(rows, &match?([^thread | _], &1))
  end

  @tag :own_worker
  test "a turn the agent ended keeps its outcome and words when its cleanup is unconfirmed, fenced",
       ctx do
    receipt = start(ctx, "claude", [:handshake, :started, {:read, "rest"}])
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :running}, 15_000
    {pid, ref, thread} = hosted(ctx, id)
    words = "Usage limit reached for this hour"
    reports(pid, ref, %{"type" => "error", "code" => "rate_limited", "vendor_message" => words})
    assert_receive {:"$gen_call", from, {:cancel, ^ref}}, 15_000
    GenServer.reply(from, :ok)
    send(pid, {:command_host_exit, ref, {:error, {:cleanup_unconfirmed, :process_group}}})
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000

    assert %{"last_result" => "failed", "failure" => "rate_limited", "holder" => "unknown"} =
             view = detail(ctx, id)

    assert view["vendor_message"] == words
    assert fenced?(ctx, thread)
    :ok = :sys.resume(ctx.s.opts[:worker])
  end

  @tag :own_worker
  test "a turn the agent completed keeps that outcome when its worker cannot be asked to end it",
       ctx do
    receipt = start(ctx, "claude", [:handshake, :started, {:read, "rest"}])
    id = receipt["task_id"]
    assert_receive {:coding_activity, _, ^id, :running}, 15_000
    {pid, ref, thread} = hosted(ctx, id)
    reports(pid, ref, %{"type" => "result", "outcome" => "completed"})
    assert_receive {:"$gen_call", from, {:cancel, ^ref}}, 15_000
    GenServer.reply(from, {:error, :worker_unavailable})
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert %{"last_result" => "completed", "holder" => "unknown"} = detail(ctx, id)
    assert fenced?(ctx, thread)
    :ok = :sys.resume(ctx.s.opts[:worker])
  end

  # An idle session started cold again is not held by Fermix until the CLI
  # binds it. An agent that fails before that, with its end unconfirmed,
  # still leaves a process that may hold the session.
  @tag :own_worker
  test "a turn that fails before its session is bound, its cleanup unconfirmed, leaves its holder unknown",
       ctx do
    {id, kept} = retained(ctx, resident())
    %{rest: {:idle, token}} = :sys.get_state(kept)
    unloaded = Process.monitor(kept)
    send(kept, {:expire, token})
    assert_receive {:DOWN, ^unloaded, :process, ^kept, :normal}, 15_000
    assert %{"holder" => "idle", "revision" => rev} = detail(ctx, id)

    # The new owner records its process group as its launch is answered;
    # once it has served the test after that, it holds its stream.
    dispatch? = &match?({:sql, :operation, [{:dispatch, _, _, _, _}]}, &1)
    relay = start_supervised!({Relay, {ctx.s.store, self(), [{:hold, dispatch?}]}})
    relayed = %{ctx | s: %{ctx.s | store: relay}}
    fields = %{"intent" => "continue", "task_id" => id, "expected_rev" => rev}
    assert {:ok, _} = turn(relayed, "codex", [{:read, "init"}, {:read, "rest"}], fields)
    assert_receive {:held, ^relay, from, request}, 15_000
    {owner, _} = owner(ctx, id)
    send(relay, {:deliver, from, request})
    assert %{stream: %{ref: _}, bound: false} = :sys.get_state(owner)
    {pid, ref, thread} = hosted(ctx, id)
    words = "no rollout found for thread id thread-A"
    reports(pid, ref, %{"type" => "error", "code" => "native_error", "vendor_message" => words})
    assert_receive {:"$gen_call", from, {:cancel, ^ref}}, 15_000
    GenServer.reply(from, :ok)
    send(pid, {:command_host_exit, ref, {:error, {:cleanup_unconfirmed, :process_group}}})
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000

    assert %{"last_result" => "failed", "failure" => "native_error", "holder" => "unknown"} =
             detail(ctx, id)

    assert fenced?(ctx, thread)
    :ok = :sys.resume(ctx.s.opts[:worker])
  end

  @tag :own_worker
  test "a Stop while the worker is still starting is answered at once and ends the turn", ctx do
    worker = ctx.s.opts[:worker]
    :ok = :sys.suspend(worker)
    receipt = start(ctx, "claude", [:handshake, :started, {:read, "rest"}])
    id = receipt["task_id"]

    stop =
      request(ctx.s, "cancel", %{
        "task_id" => id,
        "turn_id" => receipt["turn_id"],
        "expected_rev" => detail(ctx, id)["revision"]
      })

    assert {:ok, %{"status" => "stopping"}} = Service.call(ctx.s, stop)
    :ok = :sys.resume(worker)
    assert_receive {:coding_activity, _, ^id, :interrupted}, 15_000
    assert %{"last_result" => "stopped", "failure" => "owner_stop"} = detail(ctx, id)
  end

  test "a CLI that never answers its opening handshake fails the turn at a bound", ctx do
    receipt = start(ctx, "claude", [{:read, "opened"}, {:read, "rest"}])
    id = receipt["task_id"]
    s = ctx.s
    assert [{live, _}] = Registry.lookup(s.opts[:active], {s.home, s.executor_id, s.owner, id})
    %{handshake: token} = :sys.get_state(live)
    send(live, {:handshake, token})
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000
    assert %{"last_result" => "failed", "failure" => "handshake_timeout"} = detail(ctx, id)
  end

  test "a steer before the native turn starts, or to an agent that takes none, is refused" do
    s = %{
      r: %{turn_id: "turn"},
      c: %{agent: "codex"},
      steer: true,
      stopping: false,
      outcome: nil,
      bound: true,
      started: false,
      cards: %{}
    }

    steer = %{"type" => "coding_steer", "text" => "early", "expected_rev" => 1}

    assert {:reply, {:error, :steering_unavailable}, ^s} =
             Live.handle_call({:control, "actor", "turn", steer}, {self(), make_ref()}, s)

    fixed = %{s | steer: false, started: true}

    assert {:reply, {:error, :steering_unavailable}, ^fixed} =
             Live.handle_call({:control, "actor", "turn", steer}, {self(), make_ref()}, fixed)
  end
end
