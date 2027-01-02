defmodule FermixCore.Coding.ExecutionTest do
  use ExUnit.Case, async: true
  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.AgentFacts
  alias FermixCore.Coding.Executor.Attachments
  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.Commands
  alias FermixCore.Coding.Executor.Execution
  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Executor.Replies
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Executor.TerminalCards
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Home.Requests
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Segments
  alias FermixCore.Coding.Telemetry, as: CodingTelemetry
  alias FermixCore.CommandRunner
  alias FermixCore.Harness.Ledger
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Harness.Vendors
  alias FermixCore.Harness.Workspace
  alias FermixCore.Management.Lifecycle
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CatalogStub
  alias FermixTestSupport.ClaudeRequests
  alias FermixTestSupport.CodexReaders
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.LaunchRecord
  alias FermixTestSupport.ListApp
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.WatchedProcess
  alias FermixTestSupport.WireSchema
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  @schema Path.expand("../../../priv/companion/coding.schema.json", __DIR__)
          |> File.read!()
          |> Jason.decode!()
  # The listed Claude session of these tests, `SID` in a stand-in's script.
  @claude_id "0b5c6a2e-4d8f-4a1b-9c3d-2e7f6a5b4c3d"
  # What Claude Code opens every turn with.
  @opens ~S(printf '{"type":"system","subtype":"init","session_id":"SID","cwd":"%s","permissionMode":"default","model":"m"}\n' "$PWD")

  # One worker for the file, as an engine has one. A test that asks its worker
  # what runs is tagged `:own_worker`, and gets its own.
  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    root = SafeRm.make_tmp_dir!("coding-live")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    project = Path.join(root, "work")
    File.mkdir_p!(Path.join(project, ".git"))
    private = Path.join(root, "private")
    File.mkdir_p!(private)
    store = CodingStore.start!()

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
          protected: []
        ]

    phone = client(:phone, opts)
    desktop = client(:desktop, opts)
    {:ok, _} = Registry.register(opts[:registry], {:index, phone.home, phone.owner}, phone.device)
    %{phone: phone, desktop: desktop, project: project, opts: opts, store: store}
  end

  test "a live child starts without waiting for the shared SQL writer and exits if not admitted",
       ctx do
    supervisor = ctx.opts[:sessions]
    parent = self()

    admission =
      Task.async(fn ->
        assert {:ok, child} =
                 DynamicSupervisor.start_child(supervisor, {Live, {ctx.phone, "pending", self()}})

        send(parent, {:pending, child})

        receive do
          :cancel -> :ok
        after
          15_000 -> flunk("unreleased admission")
        end
      end)

    assert_receive {:pending, child}, 10_000
    ref = Process.monitor(child)
    assert {:monitored_by, owners} = Process.info(admission.pid, :monitored_by)
    assert child in owners
    assert %{active: 1} = DynamicSupervisor.count_children(supervisor)
    send(admission.pid, :cancel)
    assert :ok = Task.await(admission)
    assert_receive {:DOWN, ^ref, :process, ^child, :normal}
    assert {:ok, %{count: 0}} = MachineStore.operation(:restart_snapshot, server: ctx.store)
  end

  test "a late revocation or answer failure cannot overwrite a terminal outcome", ctx do
    stream = %{host: ctx.opts[:worker], ref: make_ref()}
    done = %{stream: stream, outcome: "completed", reason: nil, stopping: false}

    for message <- [:revoked, :answer_failed, :engine_stopping] do
      assert {:noreply, ^done} = Live.handle_info(message, done)
    end
  end

  test "valid native events preserve access and pending decision failures", ctx do
    ref = make_ref()
    stream = %{host: ctx.opts[:worker], ref: ref}
    missing = Path.join(ctx.project, "gone")
    claim = %{root: missing, cwd: missing, folder_id: "gone"}

    state = %{
      stream: stream,
      scope: ctx.phone,
      c: claim,
      buffer: "",
      resume_cli: nil,
      bound: false,
      stopping: false,
      outcome: nil,
      reason: nil,
      cards: %{}
    }

    bound = Jason.encode!(%{type: "bound", native_id: "thread"}) <> "\n"

    assert {:noreply, %{reason: "access_changed"}} =
             Live.handle_info({:command_host_data, ref, bound}, state)

    full = %{state | bound: true, cards: Map.new(1..8, &{&1, %{}})}
    ninth = Jason.encode!(%{type: "decision", ref: "ninth"}) <> "\n"

    assert {:noreply, %{reason: "too_many_decisions"}} =
             Live.handle_info({:command_host_data, ref, ninth}, full)
  end

  # Access is checked again before a launch, a resume, the prompt and each
  # steer. A store that cannot answer that check is the store's fault, named
  # the same at every one of them; only an answer that the folder changed is
  # changed access.
  test "a store fault while access is checked again is the store's, never changed access", ctx do
    {:ok, folder} = Folders.folder(ctx.project, ctx.phone, ctx.opts)
    {:ok, config} = VendorConfig.project(folder.root, folder.cwd)
    claim = Map.merge(folder, %{fingerprint: Protocol.digest(config), folder_revision: 1})

    answers = [
      {{:ok, %{approved: false, revision: 1}}, "access_changed", :access_changed},
      {{:error, {:store_unavailable, :closed}}, "store_unavailable",
       {:store_unavailable, :closed}},
      {{:error, {:store_failed, :error}}, "operation_failed", {:store_failed, :error}}
    ]

    for {answer, word, reply} <- answers do
      state = checked_state(ctx, claim, answer)
      assert {:stop, :normal, _} = Live.handle_continue({:launch, %{}}, state)
      assert_received {:settled, ^word}
      assert {:noreply, %{reason: ^word}} = Live.handle_continue(:resume, state)
      bound = Jason.encode!(%{type: "bound", native_id: "thread"}) <> "\n"

      assert {:noreply, %{reason: ^word}} =
               Live.handle_info({:command_host_data, state.stream.ref, bound}, state)

      steer = %{"type" => "coding_steer", "text" => "Keep the retry.", "expected_rev" => 2}
      running = %{state | bound: true, started: true}

      assert {:reply, {:error, ^reply}, _} =
               Live.handle_call({:control, "main", "turn", steer}, {self(), make_ref()}, running)
    end
  end

  # The same check finds a folder the computer may not read, or project
  # settings it cannot verify, with the grant intact: neither is changed
  # access. The folder keeps its own word; a fault the turn has no word for
  # is folded into the step's, and the log names it, while a steer is
  # answered with the fault's own code.
  test "a folder the computer may not read, or settings it cannot verify, is never changed access",
       ctx do
    outer = Path.join(ctx.project, "outer")
    inner = Path.join(outer, "inner")
    File.mkdir_p!(inner)
    {:ok, folder} = Folders.folder(inner, ctx.phone, ctx.opts)
    {:ok, config} = VendorConfig.project(folder.root, folder.cwd)
    claim = Map.merge(folder, %{fingerprint: Protocol.digest(config), folder_revision: 1})
    state = checked_state(ctx, claim, {:ok, %{approved: true, revision: 1}})
    bound = Jason.encode!(%{type: "bound", native_id: "thread"}) <> "\n"
    steer = %{"type" => "coding_steer", "text" => "Keep the retry.", "expected_rev" => 2}
    running = %{state | bound: true, started: true}

    steered = fn ->
      Live.handle_call({:control, "main", "turn", steer}, {self(), make_ref()}, running)
    end

    File.chmod!(outer, 0o000)
    on_exit(fn -> File.chmod(outer, 0o755) end)
    assert {:stop, :normal, _} = Live.handle_continue({:launch, %{}}, state)
    assert_received {:settled, "folder_unreadable"}
    assert {:noreply, %{reason: "folder_unreadable"}} = Live.handle_continue(:resume, state)

    assert {:noreply, %{reason: "folder_unreadable"}} =
             Live.handle_info({:command_host_data, state.stream.ref, bound}, state)

    assert {:reply, {:error, :folder_unreadable}, _} = steered.()

    File.chmod!(outer, 0o755)
    File.mkdir_p!(Path.join(inner, ".mcp.json"))

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:stop, :normal, _} = Live.handle_continue({:launch, %{}}, state)
        assert_received {:settled, "launch_failed"}

        assert {:noreply, %{reason: "input_failed"}} =
                 Live.handle_info({:command_host_data, state.stream.ref, bound}, state)
      end)

    assert length(String.split(log, ":config_unverifiable")) == 3
    assert {:reply, {:error, :config_unverifiable}, _} = steered.()
  end

  # A build's prompt carries its approved specification, read from the store
  # as the turn binds. A store that cannot answer ends the turn as the
  # store's fault.
  test "a store fault while a build's prompt is read ends the turn store_unavailable", ctx do
    {:ok, folder} = Folders.folder(ctx.project, ctx.phone, ctx.opts)
    {:ok, config} = VendorConfig.project(folder.root, folder.cwd)
    claim = Map.merge(folder, %{fingerprint: Protocol.digest(config), folder_revision: 1})
    fault = {:error, {:store_unavailable, :closed}}

    store =
      CatalogStub.start!(fn
        {:folder, _, _} -> {:ok, %{approved: true, revision: 1}}
        {:turn, {:transition, _, {:bound, "thread", _, _, _}}} -> {:ok, :running}
        {:spec, {:get, _, "spec"}} -> fault
      end)

    build = %{action: "build", spec_id: "spec", spec_digest: "d", source_revision: 1}
    bound = Jason.encode!(%{type: "bound", native_id: "thread"}) <> "\n"
    state = checked_state(ctx, claim, nil)
    state = %{state | c: Map.merge(state.c, build), scope: %{state.scope | store: store}}
    state = Map.put(state, :prompt, "Carry on.")

    assert {:noreply, %{reason: "store_unavailable"}} =
             Live.handle_info({:command_host_data, state.stream.ref, bound}, state)
  end

  defp checked_state(ctx, claim, answer) do
    test = self()

    store =
      CatalogStub.start!(fn
        {:folder, _, _} ->
          answer

        {:turn, {:settle, record, "failed", :release}} ->
          send(test, {:settled, record.failure})
          {:ok, %{}}
      end)

    c = Map.merge(claim, %{turn_id: "turn", agent: "codex", action: "start", extras: []})

    %{
      scope: Map.delete(%{ctx.phone | store: store}, :repo),
      r: %{task_id: "task", turn_id: "turn", thread_id: "thread", generation: 1},
      c: Map.put(c, :trace, CodingTelemetry.metadata(c)),
      stream: %{host: ctx.opts[:worker], ref: make_ref(), generation: 1, pgid: 1},
      loaded: %{binding: %{}},
      buffer: "",
      resume_cli: nil,
      bound: false,
      started: false,
      steer: true,
      steers: [],
      stoppable: [],
      stops: %{},
      goals: %{},
      calls: %{},
      replies: Replies.new(),
      unread: [],
      stopping: false,
      outcome: nil,
      reason: nil,
      said: nil,
      usage: nil,
      brief: %{},
      cards: %{}
    }
  end

  defp client(kind, opts) do
    who = %{
      device: Atom.to_string(kind),
      client: kind,
      role: :primary,
      owner: "main",
      caller: :independent
    }

    assert {:ok, s, _} = Service.open(who, opts)
    assert {:ok, _} = Service.call(s, request(s, "continue", %{"expected_rev" => 0}))
    s
  end

  defp draft(s) do
    assert {:ok, %{"folders" => [%{"name" => "work", "folder_id" => folder, "revision" => rev}]}} =
             Service.call(s, request(s, "folders"))

    attrs = %{
      "text" => "one confidential instruction",
      "intent" => "start",
      "agent" => "codex",
      "folder_id" => folder,
      "expected_rev" => 0
    }

    {request(s, "turn", attrs),
     request(s, "grant", %{"folder_id" => folder, "expected_rev" => rev})}
  end

  defp launch(s) do
    {send_req, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    assert {:ok, %{"task_id" => task} = receipt} = Service.call(s, send_req)
    assert_receive {:coding_activity, _, ^task, :needs_input}, 15_000
    {send_req, receipt}
  end

  defp detail(s, id) do
    assert {:ok, view} = Service.call(s, request(s, "open", %{"task_id" => id}))
    view
  end

  defp asked(s, id),
    do: Service.call(s, request(s, "status", %{"original_request_id" => id}))

  @tag :own_worker
  test "opening a draft launches nothing and an invalid target or stale grant never writes",
       ctx do
    s = ctx.phone
    {draft, grant} = draft(s)
    assert %{status: :stopped} = WorkerManager.status(ctx.opts[:worker])
    assert {:ok, %{"rows" => []}} = Service.call(s, request(s, "list"))
    assert {:error, :access_required} = Service.call(s, draft)
    assert {:ok, %{"approved" => true}} = Service.call(s, grant)
    assert {:ok, %{"approved" => true}} = Service.call(s, grant)
    assert {:error, :request_conflict} = Service.call(s, Map.put(grant, "folder_id", "other"))

    assert {:error, :expired_action} =
             Service.call(s, %{draft | "action_window" => "old", "request_id" => "expired"})

    assert %{status: :stopped} = WorkerManager.status(ctx.opts[:worker])
    refute File.exists?(Path.join(ctx.project, "starts"))
  end

  test "a Send after the CLI signs in to another account launches under it, checked on the selected worker",
       ctx do
    {req, grant} = draft(ctx.phone)
    assert {:ok, _} = Service.call(ctx.phone, grant)
    expected = ctx.opts[:worker]
    parent = self()

    check = fn "codex", opts ->
      send(parent, {:verified, opts[:worker]})
      %{vendor: "codex", ready: true, state: :ready, account_id: "changed"}
    end

    s = %{ctx.phone | opts: Keyword.put(ctx.opts, :check, check)}
    assert {:ok, %{"task_id" => task}} = Service.call(s, req)
    assert_received {:verified, ^expected}
    assert_receive {:coding_activity, _, ^task, :needs_input}, 15_000
  end

  test "another CLI login while a turn runs leaves the turn to its owner", ctx do
    {_, receipt} = launch(ctx.phone)
    other = fn v, _ -> %{vendor: v, ready: true, state: :ready, account_id: "B"} end
    desktop = %{ctx.desktop | opts: Keyword.put(ctx.opts, :check, other)}

    assert {:ok, %{"ready" => true, "state" => "ready"}} =
             Service.call(desktop, request(desktop, "check", %{"agent" => "codex"}))

    view = detail(ctx.phone, receipt["task_id"])
    assert view["active_turn_id"] == receipt["turn_id"]

    stop =
      request(ctx.phone, "cancel", %{
        "task_id" => receipt["task_id"],
        "turn_id" => receipt["turn_id"],
        "expected_rev" => view["revision"]
      })

    assert {:ok, _} = Service.call(ctx.phone, stop)
    assert_receive {:coding_activity, _, _, :interrupted}, 15_000
  end

  defp renewing_driver(task, _, _) do
    # A single write includes turn/start and the terminal error. Receipt
    # attribution must survive any packet boundary in the worker.
    script = ~S"""
    set -eu
    IFS= read -r setup
    echo '{"id":1,"result":{"userAgent":"fermix/0.177.4"}}'
    IFS= read -r initialized
    IFS= read -r start
    printf '%s\n' "$start" >> sessions
    printf '{"id":2,"result":{"thread":{"id":"same-native"},"cwd":"%s","approvalPolicy":"on-request","approvalsReviewer":"user","sandbox":{"type":"readOnly"},"model":"gpt","modelProvider":"openai"}}\n' "$PWD"
    IFS= read -r turn
    printf '%s\n' "$turn" >> sent
    case "$start" in
      *thread/resume*)
        printf '%s\n' '{"id":3,"result":{"turn":{"id":"second"}}}' '{"method":"turn/completed","params":{"threadId":"same-native","turn":{"id":"second","status":"completed"}}}'
        ;;
      *)
        printf '%s\n' '{"id":3,"result":{"turn":{"id":"first"}}}' '{"method":"error","params":{"threadId":"same-native","turnId":"first","willRetry":false,"error":{"codexErrorInfo":"unauthorized","message":"private details"}}}'
        ;;
    esac
    """

    {:ok,
     %{
       program: "/bin/sh",
       launch: CodingDriver.stays_up(),
       driver: "codex",
       extra_folders: [],
       argv: ["-c", script],
       cwd: task.cwd,
       env: %{}
     }}
  end

  # The file's first turn starts the worker, and each turn its CLI, which takes
  # most of the time on a busy machine: each step is waited for by its own name.
  defp failed_once_running!(id) do
    assert_receive {:coding_activity, _, ^id, :running}, 15_000
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000
  end

  # `renewing_driver/3`, its script first writing every argument the CLI
  # was started with after the script.
  defp arguments_driver(task, request, opts) do
    {:ok, %{argv: ["-c", script]} = launch} = renewing_driver(task, request, opts)
    {:ok, %{launch | argv: ["-c", ~S(printf '%s\n' "$@" > launched) <> "\n" <> script]}}
  end

  defp claude_resume(ctx, owners, extra_opts \\ [], fields \\ %{}, script \\ claude_script()) do
    s = ctx.phone
    {_, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    {:ok, rows} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(rows, &(&1.vendor == "claude"))
    {:ok, folder} = Folders.folder(ctx.project, source, ctx.opts)

    record =
      Map.merge(folder, %{
        native_id: @claude_id,
        agent: "claude",
        source: "cli",
        holder: "unknown",
        updated_at: 1
      })

    assert {:ok, 1} =
             MachineStore.operation({:catalog, {:page, source, [record], nil, :complete}},
               server: ctx.store
             )

    assert {:ok, %{"rows" => [task]}} = Service.call(s, request(s, "list"))
    host = ctx.opts[:home]
    cli = Path.join(host, "claude")
    File.write!(Path.join(host, "owners"), owners)
    File.write!(cli, String.replace(script, "SID", @claude_id))
    File.chmod!(cli, 0o700)

    prepare = fn launch, _, _ ->
      {:ok,
       %{
         driver: "claude",
         resume_claim: true,
         session_id: launch.native_id,
         launch: CodingDriver.stays_up(),
         program: cli,
         argv: ["--resume", launch.native_id],
         cwd: launch.cwd,
         env: %{"HOME" => host, "PATH" => "/bin:/usr/bin"}
       }}
    end

    vendor = [home: host, user: "fixture", path: "/bin:/usr/bin", claude_config_dir: host]
    opts = Keyword.merge(ctx.opts, [vendor_opts: vendor, prepare: prepare] ++ extra_opts)
    next = %{s | opts: opts}

    resume =
      request(
        next,
        "turn",
        Map.merge(
          %{
            "task_id" => task["task_id"],
            "expected_rev" => task["revision"],
            "intent" => "continue",
            "text" => "Private follow-up"
          },
          fields
        )
      )

    assert {:ok, %{"task_id" => id}} = Service.call(next, resume)
    {next, id}
  end

  # `reported` is what the CLI says before it answers `initialize`, and
  # `turn` what it says once it has read the prompt.
  defp claude_script(reported \\ "", turn \\ "") do
    ~S"""
    #!/bin/sh
    set -eu
    if [ "$1" = agents ]; then
      pid=$(cat "$HOME/child")
      case "$(cat "$HOME/owners")" in
        sole) printf '[{"sessionId":"SID","status":"idle","pid":%s}]\n' "$pid";;
        other) printf '[{"sessionId":"SID","status":"idle","pid":%s},{"sessionId":"SID","status":"busy","pid":99}]\n' "$pid";;
        quiet) printf '[{"sessionId":"SID","status":"idle","pid":%s},{"sessionId":"SID","status":"idle","pid":99}]\n' "$pid";;
        none) printf '[]\n';;
      esac
      exit 0
    fi
    printf '%s\n' "$$" > "$HOME/child"
    # Each message it reads is a row of its session's transcript.
    asked() {
      printf '%s\n' "$1" >> sent
      mkdir -p "$HOME/projects/work"
      id=$(printf '%s' "$1" | sed -E 's/.*"uuid":"([^"]+)".*/\1/')
      said=asked
      case "$1" in *'"text":"/compact'*)
        said='<command-name>/compact</command-name>'
        printf '{"type":"system","subtype":"compact_boundary","uuid":"boundary-1","sessionId":"SID"}\n' \
          >> "$HOME/projects/work/SID.jsonl";;
      esac
      printf '{"type":"user","uuid":"%s","sessionId":"SID","cwd":"%s","message":{"content":"%s"}}\n' \
        "$id" "$PWD" "$said" >> "$HOME/projects/work/SID.jsonl"
    }
    # A change of its settings is answered whenever it comes, as a turn ends too.
    changed() {
      case "$1" in *'"subtype":"apply_flag_settings"'*)
        id=$(printf '%s' "$1" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
        printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s"}}\n' "$id";;
      esac
    }
    IFS= read -r control
    req=$(printf '%s' "$control" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
    REPORTED
    printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{"current_permission_mode":"default","claude_code_version":"2.1.348"}}}\n' "$req"
    IFS= read -r prompt
    asked "$prompt"
    TURN
    echo '{"type":"result","subtype":"success","session_id":"SID","is_error":false}'
    """
    |> String.replace("REPORTED", reported)
    |> String.replace("TURN", turn)
  end

  test "Claude rechecks after initialization and sends no text when a terminal joined the same thread",
       ctx do
    {s, id} = claude_resume(ctx, "other")
    assert_receive {:coding_activity, _, ^id, status} when status in [:failed, :completed], 15_000
    assert status == :failed
    assert %{"holder" => "external", "failure" => "external_writer"} = detail(s, id)
    refute File.exists?(Path.join(ctx.project, "sent"))
  end

  # It opened there after the hold was last read, and its owner may type there
  # at any time.
  test "nor when a terminal opened the thread and sits at its prompt, which the row then says",
       ctx do
    {s, id} = claude_resume(ctx, "quiet")
    assert_receive {:coding_activity, _, ^id, status} when status in [:failed, :completed], 15_000
    assert status == :failed
    assert %{"holder" => "external", "failure" => "held_elsewhere"} = row = detail(s, id)
    assert %{"restriction" => "held_elsewhere", "activity" => "idle"} = row

    assert row["failure_message"] ==
             "This session is open in a terminal. Fork it, or close it there to continue here. That can take up to a minute."

    refute File.exists?(Path.join(ctx.project, "sent"))
  end

  test "a Claude resume with no proof of the owned CLI process is refused before any input",
       ctx do
    {s, id} = claude_resume(ctx, "none")
    assert_receive {:coding_activity, _, ^id, status} when status in [:failed, :completed], 15_000
    assert status == :failed
    assert %{"failure" => "resume_unconfirmed"} = detail(s, id)
    refute File.exists?(Path.join(ctx.project, "sent"))
  end

  test "the confirmed Claude process can receive the new instruction exactly once", ctx do
    {_, id} = claude_resume(ctx, "sole", [], %{}, claude_script("", @opens))
    # Told as the turn starts, and again as Claude names the model it runs.
    assert_receive {:coding_activity, _, ^id, :running}, 15_000
    assert_receive {:coding_activity, _, ^id, :running}, 15_000
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000

    assert [%{"message" => %{"content" => [%{"text" => "Private follow-up"}]}}] =
             read_requests(ctx.project, "sent")
  end

  # A Claude session Fermix did not start, listed in `owners`' words, whose
  # CLI is `script` and whose options and launch take the real path: Claude
  # Code's settings, as `get_settings` answers, carry what the project's
  # local settings file says. Returns the client and the session's row.
  # What the store reads of the terminal's Claude session, as a scan lists it.
  defp list_thread(ctx, hold) do
    {:ok, rows} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(rows, &(&1.vendor == "claude"))
    {:ok, folder} = Folders.folder(ctx.project, source, ctx.opts)
    record = Map.merge(folder, %{native_id: @claude_id, agent: "claude", source: "cli"})
    page = {:catalog, {:page, source, [Map.merge(record, hold)], nil, :complete}}
    assert {:ok, _} = MachineStore.operation(page, server: ctx.store)
  end

  defp claude_listed(ctx, owners, script, hold \\ %{holder: "idle"}) do
    s = ctx.phone
    {_, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    list_thread(ctx, Map.put(hold, :updated_at, 1))
    host = ctx.opts[:home]
    cli = Path.join(host, "claude")
    File.write!(Path.join(host, "owners"), owners)
    File.write!(cli, String.replace(script, "SID", @claude_id))
    File.chmod!(cli, 0o700)
    settings = Path.join(ctx.project, ".claude/settings.local.json")
    File.mkdir_p!(Path.dirname(settings))
    File.write!(settings, ~s({"model":"first"}))
    # What the terminal's own turn left there.
    row = %{type: "user", uuid: "terminal-turn", sessionId: @claude_id, cwd: ctx.project}
    history = Path.join([host, "projects", "work", @claude_id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(history))
    File.write!(history, Jason.encode!(Map.put(row, :message, %{content: "asked"})) <> "\n")

    facts = fn _task, _opts ->
      {:ok,
       %{
         version: "2.1.348",
         binary: cli,
         config: %{
           "mode" => "manual",
           "bash_sandbox" => nil,
           "settings" => Jason.decode!(File.read!(settings))
         },
         auto: false,
         default_model: "actual",
         models: [
           %{
             model: "alias",
             resolved: "actual",
             label: "Model A",
             efforts: [],
             default: true,
             overflow: false
           }
         ]
       }}
    end

    vendor = [home: host, user: "fixture", path: "/bin:/usr/bin", claude_config_dir: host]
    opts = Keyword.merge(Keyword.delete(ctx.opts, :prepare), vendor_opts: vendor)
    s = %{s | opts: Keyword.put(opts, :inspect_agent, facts)}
    assert %{"rows" => [row]} = send!(s, request(s, "list"))
    {s, row}
  end

  # The session's options, then a Send with the policy they carry.
  defp claude_options(s, row) do
    fields = Map.take(row, ~w(task_id agent folder_id))
    send!(s, request(s, "options", fields))
  end

  defp claude_send(s, row, view, text) do
    Service.call(
      s,
      request(s, "turn", %{
        "intent" => "continue",
        "task_id" => row["task_id"],
        "expected_rev" => detail(s, row["task_id"])["revision"],
        "text" => text,
        "policy_revision" => view["policy_revision"],
        "permission_id" => hd(view["permissions"])["id"]
      })
    )
  end

  # The CLI stays loaded after its result, as Claude Code does, until
  # Fermix unloads it.
  # A CLI at rest, which takes what it is told until its input closes.
  @at_rest ~S(while IFS= read -r next; do changed "$next"; done) <> "\n"

  defp kept_claude_script, do: claude_script() <> @at_rest

  # A listed Claude session whose CLI offers Ultracode, in effect or not as
  # `reported` says, its launches' arguments kept in `launched`.
  defp ultracode_listed(ctx, reported, facts \\ %{}, hold \\ %{holder: "idle"}, turn \\ @opens) do
    script =
      (claude_script(~S(printf '%s\n' "$@" > launched), turn) <>
         ~S"""
         while IFS= read -r line; do
           case "$line" in
             *'"type":"user"'*)
               asked "$line"
               TURN
               echo '{"type":"result","subtype":"success","session_id":"SID","is_error":false}' ;;
             *) changed "$line" ;;
           esac
         done
         """)
      |> String.replace("TURN", turn)

    {s, row} = claude_listed(ctx, "sole", script, hold)
    inspected = s.opts[:inspect_agent]

    offering = fn task, opts ->
      {:ok, host} = inspected.(task, opts)
      {:ok, Map.merge(host, Map.put(facts, :ultracode, reported))}
    end

    {%{s | opts: Keyword.put(s.opts, :inspect_agent, offering)}, row}
  end

  # A turn sent with the policy the options carry now, and what they say.
  defp ultracode_turn(s, id, fields) do
    view = claude_options(s, detail(s, id))

    attrs = %{
      "task_id" => id,
      "expected_rev" => detail(s, id)["revision"],
      "text" => "Next step",
      "policy_revision" => view["policy_revision"],
      "permission_id" => hd(view["permissions"])["id"]
    }

    Service.call(s, request(s, "turn", Map.merge(attrs, fields)))
  end

  defp loaded_owner(ctx, s, id) do
    assert [{pid, _}] = Registry.lookup(ctx.opts[:active], {s.home, s.executor_id, s.owner, id})
    assert %{rest: {:idle, _}} = :sys.get_state(pid)
    pid
  end

  test "a session keeps the Ultracode position its latest turn ran with, on every device", ctx do
    {s, %{"task_id" => id}} = ultracode_listed(ctx, false)
    desktop = %{ctx.desktop | opts: s.opts}
    continue = %{"intent" => "continue"}
    shown = fn client -> claude_options(client, detail(client, id))["ultracode"] end
    # A session Fermix has run no turn of shows what the CLI reports.
    assert shown.(s) == false

    assert {:ok, _} = ultracode_turn(s, id, Map.put(continue, "ultracode", true))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert stated(ctx)["ultracode"] == true
    pid = loaded_owner(ctx, s, id)
    assert shown.(s) == true and shown.(desktop) == true

    # A Send that says nothing keeps it, in the same loaded process.
    assert {:ok, _} = ultracode_turn(desktop, id, continue)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert loaded_owner(ctx, s, id) == pid
    assert shown.(s) == true

    # Another position unloads it and loads the session afresh.
    ref = Process.monitor(pid)
    assert {:ok, _} = ultracode_turn(s, id, Map.put(continue, "ultracode", false))
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert stated(ctx)["ultracode"] == false
    refute loaded_owner(ctx, s, id) == pid
    assert shown.(s) == false and shown.(desktop) == false
    assert length(read_requests(ctx.project, "sent")) == 3
  end

  # Its CLI writes to the session as it closes, and here that is looked at
  # before the Send is admitted again. The look finds no prompt, as after a
  # turn that wrote more than a look reads. A terminal may have run a turn of
  # its own there while Fermix kept the session.
  for terminal <- [false, true] do
    test "a Send that changes a setting of a kept session outlives what its CLI writes as it closes, a terminal's turn before: #{terminal}",
         ctx do
      {s, %{"task_id" => id}} = ultracode_listed(ctx, false)
      off = %{"intent" => "continue", "ultracode" => false}
      assert {:ok, _} = ultracode_turn(s, id, off)
      assert_receive {:coding_activity, _, ^id, :completed}, 15_000
      pid = loaded_owner(ctx, s, id)
      rested(ctx)
      now = System.os_time(:second)
      asked = %{holder: nil, native_turn: "terminal-1", updated_at: now - 300}
      if unquote(terminal), do: list_thread(ctx, asked)

      # The owner's cancel comes to this test, which passes it to its worker
      # after the look.
      %{stream: %{ref: ref, host: worker}} = :sys.get_state(pid)
      test = self()
      :sys.replace_state(pid, &put_in(&1.stream.host, test))
      next = Task.async(fn -> ultracode_turn(s, id, %{off | "ultracode" => true}) end)
      assert_receive {:"$gen_call", from, {:cancel, ^ref}}, 15_000
      list_thread(ctx, %{holder: nil, native_turn: nil, updated_at: System.os_time(:second)})
      send(worker, {:"$gen_call", from, {:cancel, ref}})

      assert {:ok, _} = Task.await(next, 60_000)
      assert_receive {:coding_activity, _, ^id, :completed}, 15_000
      assert stated(ctx)["ultracode"] == true
    end
  end

  # Ten minutes pass for every turn that ended.
  defp rested(ctx) do
    {:ok, conn} = Sqlite3.open(:sys.get_state(ctx.store).path, mode: :readwrite)

    :ok =
      Sqlite3.execute(conn, """
      UPDATE coding_turns SET ended_at=ended_at-600;
      UPDATE coding_tasks SET updated_at=updated_at-600;
      UPDATE coding_threads SET observed_at=observed_at-600,closed_at=closed_at-600;
      """)

    :ok = Sqlite3.close(conn)
  end

  # Three rows, two of which run the same model.
  defp two_ways_to_run do
    row = fn model, resolved, default ->
      fields = %{model: model, resolved: resolved, label: model, efforts: ~w(low high max)}
      Map.merge(fields, %{default: default, overflow: false})
    end

    %{
      models: [
        row.("first", "actual", true),
        row.("other", "elsewhere", false),
        row.("second", "actual", false)
      ]
    }
  end

  # The label of the row the options name as running, and the effort's word.
  defp running(client, id) do
    view = claude_options(client, detail(client, id))

    case Enum.find(view["models"], &(&1["id"] == view["effective_model_id"])) do
      nil -> {nil, view["effective_effort_id"]}
      row -> {row["label"], effort_name(row, view["effective_effort_id"])}
    end
  end

  defp effort_name(_row, nil), do: nil
  defp effort_name(row, id), do: Enum.find(row["efforts"], &(&1["id"] == id))["name"]

  # A Send of `label`'s row and, unless nil, its effort `name`.
  defp picked(s, id, label, name) do
    view = claude_options(s, detail(s, id))
    row = Enum.find(view["models"], &(&1["label"] == label))
    fields = %{"intent" => "continue", "model_id" => row["id"]}
    effort = Enum.find(row["efforts"], &(&1["name"] == name))
    fields = if effort, do: Map.put(fields, "effort_id", effort["id"]), else: fields
    assert {:ok, _} = ultracode_turn(s, id, fields)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
  end

  test "a session's options name the row and effort it runs, the same on every device", ctx do
    hold = %{holder: "idle", model: "actual"}
    # The stand-in reports the model it runs, as Claude Code does.
    reports = ~S"""
    case "$*" in *'--model other'*) model=elsewhere;; *) model=actual;; esac
    printf '{"type":"system","subtype":"init","session_id":"SID","cwd":"%s","permissionMode":"default","model":"%s"}\n' "$PWD" "$model"
    """

    {s, %{"task_id" => id}} = ultracode_listed(ctx, nil, two_ways_to_run(), hold, reports)
    desktop = %{ctx.desktop | opts: s.opts}
    # Fermix has run no turn of it: the first row that runs the model, and no effort known.
    assert running(s, id) == {"first", nil}

    picked(s, id, "second", "High")
    assert running(s, id) == {"second", "High"} and running(desktop, id) == {"second", "High"}
    pid = loaded_owner(ctx, s, id)

    # A follow-up that names neither keeps the model and the effort, in the
    # same loaded process. It is sent by the model's own name, not as the row
    # the owner picked, so the first row that runs the model is the one it runs.
    assert {:ok, _} = ultracode_turn(desktop, id, %{"intent" => "continue"})
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert loaded_owner(ctx, s, id) == pid
    assert running(s, id) == {"first", "High"}

    picked(s, id, "second", "Maximum")
    assert running(desktop, id) == {"second", "Maximum"}

    assert ["--effort", "max"] ==
             ctx |> launched() |> Enum.drop_while(&(&1 != "--effort")) |> Enum.take(2)

    # A model named with no effort runs at that model's own, the one the
    # kept process already runs included.
    picked(s, id, "second", nil)
    assert running(s, id) == {"second", nil}
    refute "--effort" in launched(ctx)
    picked(s, id, "other", nil)
    assert running(s, id) == {"other", nil}
    refute "--effort" in launched(ctx)

    # The effort sent for one model is not kept for another the owner chose
    # in the terminal since.
    picked(s, id, "other", "High")
    assert running(s, id) == {"other", "High"}
    list_thread(ctx, %{holder: "idle", model: "actual", updated_at: 9_999_999_999})
    assert running(s, id) == {"first", nil}
  end

  test "a session on a model no row runs names no row and no effort", ctx do
    hold = %{holder: "idle", model: "withdrawn"}
    {s, %{"task_id" => id} = row} = ultracode_listed(ctx, nil, two_ways_to_run(), hold)
    view = claude_options(s, row)
    assert view["effective_model"] == "withdrawn"
    refute Map.has_key?(view, "effective_model_id") or Map.has_key?(view, "effective_effort_id")
    draft = send!(s, request(s, "options", Map.take(detail(s, id), ~w(agent folder_id))))
    refute Map.has_key?(draft, "effective_model_id")
  end

  test "a session last run with Ultracode off stays off though the CLI's own settings turn it on",
       ctx do
    {s, %{"task_id" => id} = row} = ultracode_listed(ctx, true)
    assert claude_options(s, row)["ultracode"] == true
    assert {:ok, _} = ultracode_turn(s, id, %{"intent" => "continue", "ultracode" => false})
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert claude_options(s, detail(s, id))["ultracode"] == false
  end

  # A turn on the model that the launch's row resolves to (`fast_listed/2`).
  @runs_model ~S"""
  case "$(sed -n '/^--model$/{n;p;}' launched)" in other) model=elsewhere ;; *) model=actual ;; esac
  printf '{"type":"system","subtype":"init","session_id":"SID","cwd":"%s","permissionMode":"default","model":"%s"}\n' "$PWD" "$model"
  """

  # A listed Claude session of two models, the first of which can be run faster, and the app
  # that draws the switch.
  defp fast_listed(ctx, on) do
    row = fn model, resolved, default ->
      fields = %{model: model, resolved: resolved, label: model, efforts: []}
      Map.merge(fields, %{default: default, overflow: false})
    end

    rows = [Map.put(row.("first", "actual", true), :fast, %{}), row.("other", "elsewhere", false)]
    hold = %{holder: "idle", model: "actual"}
    facts = %{models: rows, fast: on}
    {s, %{"task_id" => id}} = ultracode_listed(ctx, nil, facts, hold, @runs_model)
    {%{s | opts: Keyword.put(s.opts, :draws_fast, true)}, id}
  end

  defp fast_turn(s, id, fields) do
    menu = claude_options(s, detail(s, id))["models"]
    row = fn label -> Enum.find(menu, &(&1["label"] == label))["id"] end
    fields = Map.replace_lazy(fields, "model_id", row)
    assert {:ok, _} = ultracode_turn(s, id, Map.put(fields, "intent", "continue"))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
  end

  test "a session keeps the fast mode its owner chose for it, on every device", ctx do
    {s, id} = fast_listed(ctx, true)
    desktop = %{ctx.desktop | opts: s.opts}
    shown = fn client -> claude_options(client, detail(client, id))["fast"] end
    # A session Fermix has run no turn of shows what the owner's settings have.
    assert shown.(s) == true

    fast_turn(s, id, %{"fast" => false})
    assert stated(ctx)["fastMode"] == false
    pid = loaded_owner(ctx, s, id)
    assert shown.(s) == false and shown.(desktop) == false

    # One that says nothing keeps it, in the same loaded process, and so does an app that does
    # not draw the switch.
    fast_turn(%{desktop | opts: Keyword.delete(s.opts, :draws_fast)}, id, %{})
    assert loaded_owner(ctx, s, id) == pid

    # Another position unloads it and loads the session afresh.
    ref = Process.monitor(pid)
    fast_turn(s, id, %{"fast" => true})
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000
    assert stated(ctx)["fastMode"] == true

    # A model without it is sent nothing of it, and the position stands for the way back.
    fast_turn(s, id, %{"model_id" => "other"})
    refute is_map_key(stated(ctx), "fastMode")
    assert shown.(s) == true and shown.(desktop) == true
  end

  # Fast mode costs, so a turn that named none must not keep a session in it that the owner
  # then turned off where they had turned it on.
  test "a session nobody chose fast mode for follows the owner's settings of the harness", ctx do
    {s, id} = fast_listed(ctx, true)
    plain = %{s | opts: Keyword.delete(s.opts, :draws_fast)}
    fast_turn(plain, id, %{})
    assert stated(ctx)["fastMode"] == true

    pid = loaded_owner(ctx, s, id)
    ref = Process.monitor(pid)
    send(pid, :release)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000

    # A change of the settings file has the program asked again.
    inspected = s.opts[:inspect_agent]

    read = fn task, opts ->
      with {:ok, h} <- inspected.(task, opts), do: {:ok, %{h | fast: false}}
    end

    files = Vendors.settings_files("claude", s.opts[:vendor_opts])
    assert file = Enum.find(files, &String.starts_with?(&1, ctx.opts[:home]))
    File.write!(file, ~s({"fastMode": false}))
    off = &%{&1 | opts: Keyword.put(&1.opts, :inspect_agent, read)}
    assert claude_options(off.(s), detail(s, id))["fast"] == false
    fast_turn(off.(plain), id, %{})
    assert stated(ctx)["fastMode"] == false
  end

  test "a fork starts from its source's Ultracode position and fast mode", ctx do
    row = %{model: "alias", resolved: "actual", label: "Model A", efforts: [], default: true}
    quick = %{models: [Map.merge(row, %{overflow: false, fast: %{}})], fast: false}
    hold = %{holder: "idle"}
    {s, %{"task_id" => id}} = ultracode_listed(ctx, false, quick, hold, @runs_model)
    s = %{s | opts: Keyword.put(s.opts, :draws_fast, true)}
    both = %{"intent" => "continue", "ultracode" => true, "fast" => true}
    assert {:ok, _} = ultracode_turn(s, id, both)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    pid = loaded_owner(ctx, s, id)
    ref = Process.monitor(pid)
    send(pid, :release)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000

    assert {:ok, %{"task_id" => fork}} = ultracode_turn(s, id, %{"intent" => "fork"})
    refute fork == id
    # The scripted CLI answers under the source's ID, so the turn itself
    # fails; what the fork was launched with and keeps is what counts here.
    assert_receive {:coding_activity, _, ^fork, :failed}, 15_000

    assert "--fork-session" in launched(ctx)
    assert %{"ultracode" => true, "fastMode" => true} = stated(ctx)
    assert %{"ultracode" => true, "fast" => true} = claude_options(s, detail(s, fork))
  end

  # What Claude Code says of a turn, and of one that shortens its session at its own command.
  @shortens @opens <>
              "\n" <>
              ~S"""
              case "${line:-$prompt}" in *'"text":"/compact'*)
                echo '{"type":"system","subtype":"status","status":"compacting","session_id":"SID"}'
                echo '{"type":"system","subtype":"compact_boundary","session_id":"SID","uuid":"boundary-1"}';;
              esac
              """

  # The choice of permissions that `view` calls `label`, as a Send names it.
  defp permission(view, label) do
    assert %{"id" => id} = Enum.find(view["permissions"], &(&1["label"] == label))
    %{"permission_id" => id}
  end

  # Asks for the session to be shortened, as the app that draws that does.
  defp shorten(s, id, more \\ %{}) do
    fields = %{
      "intent" => "compact",
      "task_id" => id,
      "expected_rev" => detail(s, id)["revision"],
      "policy_revision" => claude_options(s, detail(s, id))["policy_revision"]
    }

    Service.call(s, request(s, "turn", Map.merge(fields, more)))
  end

  # Claude Code is sent its own command. Its history has no turn for what comes of it, so the
  # process that is kept is still at the session's last turn for the message behind it.
  test "a Claude session is shortened in a turn of its own, with all that it runs with", ctx do
    hold = %{holder: "idle"}
    {s, %{"task_id" => id}} = ultracode_listed(ctx, false, %{}, hold, @shortens)
    manual = fn -> permission(claude_options(s, detail(s, id)), "Manual") end
    first = Map.merge(manual.(), %{"intent" => "continue", "ultracode" => true})
    assert {:ok, _} = ultracode_turn(s, id, first)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    pid = loaded_owner(ctx, s, id)
    title = detail(s, id)["title"]

    words = %{"request_id" => "shorten", "text" => "Keep the crates"}
    assert {:ok, %{"task_id" => ^id, "turn_id" => turn}} = shorten(s, id, words)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert loaded_owner(ctx, s, id) == pid
    assert {:ok, %{"status" => "completed", "turn_id" => ^turn}} = asked(s, "shorten")

    # History has the compaction, in the turn before it, and nothing of the command.
    history = send!(s, request(s, "history", %{"task_id" => id}))
    assert [%{"turn_ref" => ref}, compacted] = Enum.take(history["items"], -2)
    assert %{"kind" => "compaction", "turn_ref" => ^ref} = compacted
    refute inspect(history) =~ "/compact"
    assert %{"title" => ^title, "last_result" => "completed"} = detail(s, id)

    details = send!(s, request(s, "details", %{"task_id" => id}))
    assert ["compact", "continue" | _] = Enum.map(details["turns"], & &1["intent"])

    # It said nothing of Ultracode, and the message behind it runs where both did.
    assert {:ok, _} = ultracode_turn(s, id, Map.put(manual.(), "intent", "continue"))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert loaded_owner(ctx, s, id) == pid
    assert [_, command, _] = Enum.map(sent(ctx), & &1["message"]["content"])
    assert [%{"text" => "/compact Keep the crates"}] = command
  end

  test "a Claude session that is not loaded is opened to be shortened, and words are no must",
       ctx do
    {s, %{"task_id" => id}} = ultracode_listed(ctx, nil, %{}, %{holder: "idle"}, @shortens)
    assert {:error, :stale_options} = shorten(s, id, %{"policy_revision" => "older"})
    # Nobody chose yet what Fermix runs it with, which it must be told as by a message.
    assert {:error, :permission_required} = shorten(s, id)
    assert {:ok, _} = shorten(s, id, permission(claude_options(s, detail(s, id)), "Manual"))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    pid = loaded_owner(ctx, s, id)
    ref = Process.monitor(pid)
    send(pid, :release)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000

    assert {:ok, _} = shorten(s, id)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    opened = loaded_owner(ctx, s, id)
    refute opened == pid
    assert "--resume" in launched(ctx)
    assert [%{"text" => "/compact"}] = List.last(sent(ctx))["message"]["content"]
    history = send!(s, request(s, "history", %{"task_id" => id}))
    assert %{"kind" => "compaction"} = List.last(history["items"])

    # The message behind it runs in the process that was opened for it.
    manual = permission(claude_options(s, detail(s, id)), "Manual")
    assert {:ok, _} = ultracode_turn(s, id, Map.put(manual, "intent", "continue"))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert loaded_owner(ctx, s, id) == opened
  end

  # What Claude Code says of a turn, and then that its commands are others now.
  @relists @opens <>
             "\n" <>
             ~S"""
             case "${line:-$prompt}" in *shelf*)
               echo '{"type":"system","subtype":"commands_changed","commands":[{"name":"shelf"}]}' ;;
             esac
             """

  # That session, whose program lists what `names` says now, and the app that draws it.
  defp commands_listed(ctx, names, turn \\ @relists) do
    said = start_supervised!({Agent, fn -> names end})
    {s, %{"task_id" => id}} = ultracode_listed(ctx, nil, %{}, %{holder: "idle"}, turn)
    probe = s.opts[:inspect_agent]

    listing = fn task, opts ->
      {:ok, facts} = probe.(task, opts)
      rows = for name <- Agent.get(said, & &1), do: %{name: name, kind: "command", sign: "/"}
      {:ok, Map.put(facts, :commands, Commands.kept("claude", rows))}
    end

    s = %{s | opts: Keyword.merge(s.opts, inspect_agent: listing, draws_commands: true)}
    {reported(s), id, said}
  end

  # `s`, whose facts tell this test of each report that reaches them.
  defp reported(s) do
    told = fn
      test, {:in, {:"$gen_cast", {:relisted, %{folder_id: id}}}}, _process ->
        send(test, {:reported, id})
        test

      test, _event, _process ->
        test
    end

    :ok = :sys.install(s.opts[:agent_facts], {told, self()})
    s
  end

  defp commands(s, id) do
    fields = Map.take(detail(s, id), ~w(task_id agent folder_id))
    send!(s, request(s, "commands", fields))["commands"]
  end

  # Claude Code runs a command that a message starts with, so the words are all it is sent.
  test "a message written with a command goes to Claude Code as its words alone", ctx do
    {s, id, _said} = commands_listed(ctx, ~w(orchard))
    assert [%{"id" => command, "insert" => "/orchard ", "name" => "orchard"}] = commands(s, id)
    fields = %{"intent" => "continue", "text" => "/orchard north", "command_id" => command}
    assert {:ok, _} = ultracode_turn(s, id, fields)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert [%{"message" => %{"content" => [said]}} = message] = sent(ctx)
    assert said == %{"type" => "text", "text" => "/orchard north"}
    refute Jason.encode!(message) =~ command

    # One that an app names and the list no longer has is no message at all.
    gone = %{fields | "command_id" => "no-such-command"}
    revision = detail(s, id)["revision"]
    assert {:error, :command_unavailable} = ultracode_turn(s, id, gone)
    assert length(sent(ctx)) == 1
    assert detail(s, id)["revision"] == revision

    # The session at rest keeps what it was opened with, but for the owner's commands.
    key = {s.home, s.executor_id, s.owner, id}
    assert [{_pid, {:idle, %{host: host}}}] = Registry.lookup(ctx.opts[:active], key)
    assert %{models: [_ | _]} = host
    refute is_map_key(host, :commands)
  end

  # Each process of it says so once, and nearly always with nothing new. So its word is only that
  # the list is read again the next time it is asked for.
  test "a running session that hears of other commands has the list read at the next asking",
       ctx do
    {s, id, said} = commands_listed(ctx, ~w(orchard))
    assert [%{"name" => "orchard"}] = commands(s, id)
    Agent.update(said, fn _ -> ~w(orchard shelf) end)
    folder = detail(s, id)["folder_id"]
    executor = s.executor_id

    assert {:ok, _} =
             ultracode_turn(s, id, %{"intent" => "continue", "text" => "Count the shelf"})

    assert_receive {:reported, ^folder}, 15_000
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert map_size(:sys.get_state(s.opts[:agent_facts]).reads) == 0
    refute_received {:coding_commands, _, _, _}

    # What is kept is given, and the other list is told once the program said it.
    assert [%{"name" => "orchard"}] = commands(s, id)
    assert_receive {:coding_commands, ^executor, "claude", ^folder}, 15_000
    assert [_, %{"name" => "shelf"}] = commands(s, id)
  end

  test "only an app that can ask for it is offered to have a session shortened, or its files back",
       ctx do
    {s, %{"task_id" => id}} = ultracode_listed(ctx, nil, %{}, %{holder: "idle"}, @shortens)
    asks = %{s | opts: Keyword.put(s.opts, :draws_compact, true)}
    takes_back = %{s | opts: Keyword.put(s.opts, :draws_rewind, true)}

    # Each look finds a write long after the one before it, and after its listing at 1.
    rows = fn s, at ->
      assert %{"rows" => [row], "change_cursor" => cursor} = send!(s, request(s, "list"))
      list_thread(ctx, %{holder: "idle", updated_at: at})
      assert %{"rows" => [moved]} = send!(s, request(s, "changes", %{"cursor" => cursor}))
      assert %{} = opened = send!(s, request(s, "open", %{"task_id" => id}))
      for row <- [row, moved, opened], do: row["allowed_actions"]
    end

    free = ~w(open history options turn fork compact update forget)
    assert rows.(asks, 1_000) == [free, free, free]
    assert rows.(s, 2_000) == List.duplicate(free -- ["compact"], 3)
    files = ~w(open history options turn fork restore_files update forget)
    assert rows.(takes_back, 2_500) == [files, files, files]

    # While a terminal has it there is no turn to start, and none that shortens it.
    list_thread(ctx, %{holder: "external", updated_at: 3_000})
    refute "compact" in detail(asks, id)["allowed_actions"]
    refute "restore_files" in detail(takes_back, id)["allowed_actions"]
    assert {:error, refusal} = shorten(asks, id)
    assert refusal in [:external_writer, :held_elsewhere]
    refute File.exists?(Path.join(ctx.project, "sent"))
  end

  # A turn that shortens its session, told to a driver as one and not as a message. It ends
  # only as it is stopped, or at once where the folder says that there is nothing to do, or
  # that a turn of the harness's own came before it.
  defp shortening_driver(task, _, _) do
    script = ~S"""
    set -eu
    IFS= read -r open
    echo '{"type":"bound","native_id":"thread-k"}'
    IFS= read -r told
    printf '%s\n' "$told" >> told
    case "$told" in
      *'"type":"compact"'*)
        echo '{"type":"started","model":"meadow"}'
        if [ -e nothing ]; then
          echo '{"type":"error","code":"not_compacted","vendor_message":"Nothing to shorten."}'
          exit 0
        fi
        if [ -e queued ]; then
          echo '{"type":"item","kind":"reply","item_id":"k2","phase":"final","text":"Forty crates."}'
          echo '{"type":"item","kind":"compaction","item_id":"k1","phase":"final"}'
          echo '{"type":"result","outcome":"completed"}'
          exit 0
        fi
        echo '{"type":"item","kind":"compaction","item_id":"k1","phase":"started"}'
        IFS= read -r stop
        printf '%s\n' "$stop" >> told
        echo '{"type":"result","outcome":"interrupted"}' ;;
      *)
        echo '{"type":"started","native_turn":"turn-k"}'
        echo '{"type":"result","outcome":"completed"}' ;;
    esac
    """

    {:ok,
     %{
       program: "/bin/sh",
       launch: CodingDriver.stays_up(),
       argv: ["-c", script],
       cwd: task.cwd,
       env: %{},
       interrupt: true,
       steer: true
     }}
  end

  test "a turn that shortens its session is stopped as any is, and takes no steer", ctx do
    opts = Keyword.merge(ctx.opts, prepare: &shortening_driver/3, draws_compact: true)
    s = %{ctx.phone | opts: opts}
    {start, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    id = finished(ctx, s, start)

    compact = fn more ->
      fields = %{"intent" => "compact", "task_id" => id}
      fields = Map.put(fields, "expected_rev", detail(s, id)["revision"])
      request(s, "turn", Map.merge(fields, more))
    end

    {:ok, _} = Registry.register(ctx.opts[:registry], {:index, s.home, s.owner}, :desktop)
    # Codex has no words for it.
    assert {:error, :unknown_field} = Service.call(s, compact.(%{"text" => "Keep the crates"}))
    assert {:error, {:stale_revision, _}} = Service.call(s, compact.(%{"expected_rev" => 99}))
    assert {:ok, %{"turn_id" => turn} = r} = Service.call(s, compact.(%{}))
    progressed(id, 1)

    running = detail(s, id)
    assert %{"activity" => "running", "items" => [%{"kind" => "compaction"} = item]} = running
    refute is_map_key(item, "turn_ref")
    assert "cancel" in running["allowed_actions"]
    for action <- ~w(steer turn compact), do: refute(action in running["allowed_actions"])

    attrs = %{"task_id" => id, "turn_id" => turn, "expected_rev" => r["revision"]}
    steer = request(s, "steer", Map.put(attrs, "text", "And the baskets"))
    assert {:error, :steering_unavailable} = Service.call(s, steer)
    assert {:error, :turn_active} = Service.call(s, compact.(%{}))

    assert {:ok, %{"status" => "stopping"}} = Service.call(s, request(s, "cancel", attrs))
    assert_receive {:coding_activity, _, ^id, :interrupted}, 15_000
    ended(ctx, s, id)
    assert %{"last_result" => "stopped", "allowed_actions" => actions} = detail(s, id)
    assert "compact" in actions

    told = read_requests(ctx.project, "told")
    assert [%{"type" => "send"}, compact, %{"type" => "interrupt"}] = told
    assert compact == %{"type" => "compact"}
  end

  test "a session that was not shortened says so, in its harness's words, until its next turn",
       ctx do
    opts = Keyword.merge(ctx.opts, prepare: &shortening_driver/3, draws_compact: true)
    s = %{ctx.phone | opts: opts}
    {start, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    id = finished(ctx, s, start)
    File.write!(Path.join(ctx.project, "nothing"), "")

    turn = fn result, fields ->
      fields = Map.merge(fields, %{"task_id" => id, "expected_rev" => detail(s, id)["revision"]})
      assert {:ok, _} = Service.call(s, request(s, "turn", fields))
      how = String.to_existing_atom(result)
      assert_receive {:coding_activity, _, ^id, ^how}, 15_000
      ended(ctx, s, id)
      view = detail(s, id)
      assert WireSchema.errors(view, WireSchema.ref("coding_open_result"), @schema) == []
      assert view["last_result"] == result
      [newest | _] = send!(s, request(s, "details", %{"task_id" => id}))["turns"]
      said = ~w(failure failure_message vendor_message)
      assert Map.take(newest, said) == Map.take(view, said)
      Enum.map(said, &view[&1])
    end

    why = "The session was not compressed. It is as it was, and you can go on with it."
    told = ["not_compacted", why, "Nothing to shorten."]
    assert turn.("failed", %{"intent" => "compact"}) == told
    assert turn.("completed", %{"intent" => "continue", "text" => "Go on"}) == [nil, nil, nil]

    # What the harness says in a turn of its own before it is not about it.
    SafeRm.rm!(Path.join(ctx.project, "nothing"))
    File.write!(Path.join(ctx.project, "queued"), "")
    assert turn.("completed", %{"intent" => "compact"}) == [nil, nil, nil]
  end

  # A request that waits in the listed session's terminal, as the store has one.
  defp terminal_card(ctx) do
    ask = &MachineStore.operation({:turn, {:terminal, &1}}, server: ctx.store)
    {:ok, session} = ask.({:session, "claude", @claude_id})
    {:ok, turn} = ask.({:turn, session, "terminal-turn"})
    card = %{decision_id: "card-1", turn_id: turn, digest: "d", request_id: "request-1"}
    assert {:ok, _at} = ask.({:ask, session, card})
    {ask, session, card}
  end

  test "a session whose request waits in a terminal can be forked, and takes no turn", ctx do
    working = %{holder: "external", quiet: false}
    {s, %{"task_id" => id}} = ultracode_listed(ctx, false, %{}, working)
    {_ask, _session, %{turn_id: turn}} = terminal_card(ctx)
    forked_only(s, id, %{"activity" => "needs_answer", "active_turn_id" => turn})
  end

  test "so can one whose request was answered, with nothing that confirms it yet", ctx do
    working = %{holder: "external", quiet: false}
    {s, %{"task_id" => id}} = ultracode_listed(ctx, false, %{}, working)
    {ask, session, card} = terminal_card(ctx)
    assert {:ok, :claimed} = ask.({:claim, session, card, "phone", "answer-1"})
    forked_only(s, id, %{"activity" => "open_elsewhere", "active_turn_id" => nil})
  end

  test "so can one a terminal has at its prompt, which the fork leaves as it was", ctx do
    {s, %{"task_id" => id}} =
      ultracode_listed(ctx, false, %{}, %{holder: "external", quiet: true})

    waits = %{"activity" => "idle", "holder" => "external", "restriction" => "held_elsewhere"}
    forked_only(s, id, waits, :held_elsewhere)
    assert "--fork-session" in launched(ctx)
  end

  defp forked_only(s, id, waits, refusal \\ :external_writer) do
    assert Map.take(detail(s, id), Map.keys(waits)) == waits
    assert {:error, ^refusal} = ultracode_turn(s, id, %{"intent" => "continue"})
    assert {:ok, %{"task_id" => fork}} = ultracode_turn(s, id, %{"intent" => "fork"})
    refute fork == id
    assert %{"purpose" => "fork", "source_task" => ^id} = detail(s, fork)
    # As above, the scripted CLI fails the fork's turn.
    assert_receive {:coding_activity, _, ^fork, :failed}, 15_000
    assert Map.take(detail(s, id), Map.keys(waits)) == waits
  end

  test "a Send naming fast mode for a model without it starts nothing", ctx do
    {s, id} = fast_listed(ctx, true)
    view = claude_options(s, detail(s, id))
    %{"id" => other} = Enum.find(view["models"], &(&1["label"] == "other"))

    for on <- [true, false] do
      fields = %{"intent" => "continue", "model_id" => other, "fast" => on}
      assert {:error, :fast_unavailable} = ultracode_turn(s, id, fields)
    end

    assert detail(s, id)["activity"] == "idle"
    refute File.exists?(Path.join(ctx.project, "launched"))
  end

  test "a Send naming Ultracode where the CLI does not offer it starts nothing", ctx do
    {s, %{"task_id" => id}} = ultracode_listed(ctx, nil)

    assert {:error, :ultracode_unavailable} =
             ultracode_turn(s, id, %{"intent" => "continue", "ultracode" => false})

    refute File.exists?(Path.join(ctx.project, "launched"))
    said = Protocol.error("r", :ultracode_unavailable)
    assert said.code == "ultracode_unavailable" and said.message =~ "Ultracode"
  end

  test "after the project's settings change outside the agent, one options read lets the next Send through",
       ctx do
    {s, row} = claude_listed(ctx, "sole", kept_claude_script())
    id = row["task_id"]
    first = claude_options(s, row)
    assert {:ok, _} = claude_send(s, row, first, "First follow-up")
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert [{pid, _}] = Registry.lookup(ctx.opts[:active], {s.home, s.executor_id, s.owner, id})
    # The owner publishes the outcome before it takes its idle value: sync on it first.
    assert %{rest: {:idle, _}} = :sys.get_state(pid)

    File.write!(Path.join(ctx.project, ".claude/settings.local.json"), ~s({"model":"second"}))
    assert {:error, :stale_options} = claude_send(s, row, first, "Refused follow-up")

    second = claude_options(s, row)
    assert {:ok, _} = claude_send(s, row, second, "Second follow-up")
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000

    assert ["First follow-up", "Second follow-up"] =
             for(%{"message" => %{"content" => [%{"text" => t}]}} <- sent(ctx), do: t)
  end

  defp sent(ctx), do: read_requests(ctx.project, "sent")

  # What Claude Code's live list says when a refusal looks at it once more.
  defp listing(s, answer) do
    test = self()

    holds = fn "claude", _opts ->
      send(test, :listed)
      with {:ok, entries} <- answer, do: {:ok, ClaudeHost.holds(entries)}
    end

    %{s | opts: Keyword.put(s.opts, :holds, holds)}
  end

  defp beside(status), do: {:ok, [%{"sessionId" => @claude_id, "pid" => 99, "status" => status}]}

  # The terminal would never show what was sent, and goes on from its own
  # conversation.
  test "a Claude session a terminal holds at its prompt takes no turn, and its CLI never starts",
       ctx do
    hold = %{holder: "external", quiet: true}
    {s, row} = claude_listed(ctx, "quiet", claude_script(), hold)
    assert %{"holder" => "external", "activity" => "idle"} = row
    assert row["restriction"] == "held_elsewhere"
    assert row["allowed_actions"] == ~w(open history fork update forget)
    view = %{"policy_revision" => "policy", "permissions" => [%{"id" => "manual"}]}

    # The list is read once before the refusal; one nobody can read changes nothing.
    for answer <- [beside("idle"), {:error, :agent_list_unavailable}] do
      s = listing(s, answer)
      assert {:error, :held_elsewhere} = claude_send(s, row, view, "Never sent")
      assert_received :listed
      refute_received :listed
    end

    # At work there by now, as the list says.
    assert {:error, :external_writer} =
             s |> listing(beside("busy")) |> claude_send(row, view, "Never sent")

    refute File.exists?(Path.join(ctx.project, "sent"))
    refute File.exists?(Path.join(ctx.opts[:home], "child"))
  end

  # Nobody had it open, so nothing had read the list since the terminal closed.
  test "a turn goes in where the terminal closed since its hold was read, sent once", ctx do
    hold = %{holder: "external", quiet: true}
    {s, row} = claude_listed(ctx, "sole", claude_script(), hold)
    id = row["task_id"]
    s = listing(s, {:ok, []})
    view = claude_options(s, row)
    stale = detail(s, id)["revision"]
    assert {:ok, _} = claude_send(s, row, view, "After the terminal")
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert_received :listed
    refute_received :listed
    assert [%{"message" => %{"content" => [%{"text" => "After the terminal"}]}}] = sent(ctx)
    assert detail(s, id)["revision"] > stale
  end

  # At the limit the Send is admitted twice, once more after another session
  # unloaded, and the first look moved the hold the owner was shown.
  test "a turn goes in where the terminal closed, also after a wait for another session to unload",
       ctx do
    {s, %{"task_id" => kept}} = ultracode_listed(ctx, nil)
    s = %{s | opts: Keyword.put(s.opts, :total_memory_bytes, 2 * 1024 ** 3)}
    assert {:ok, _} = ultracode_turn(s, kept, %{"intent" => "continue"})
    assert_receive {:coding_activity, _, ^kept, :completed}, 15_000
    unloaded = Process.monitor(loaded_owner(ctx, s, kept))

    other = "0b7c1d52-5a43-4b0c-9a60-4a1be6f0c7d1"
    hold = %{native_id: other, holder: "external", quiet: true, title: "Other", updated_at: 2}
    list_thread(ctx, hold)
    history = &Path.join([ctx.opts[:home], "projects", "work", &1 <> ".jsonl"])
    asked = File.read!(history.(@claude_id))
    File.write!(history.(other), String.replace(asked, @claude_id, other))
    %{"rows" => rows} = send!(s, request(s, "list"))
    row = Enum.find(rows, &(&1["task_id"] != kept))
    assert row["restriction"] == "held_elsewhere"
    s = listing(s, {:ok, []})
    assert {:ok, _} = claude_send(s, row, claude_options(s, row), "After the terminal")
    assert_receive {:DOWN, ^unloaded, :process, _, :normal}, 15_000
    assert_received :listed
    refute_received :listed
  end

  # What moved between the owner's look and that read is still looked at first.
  test "a Send older than what the session shows is refused, whatever became of its hold", ctx do
    {s, row} = claude_listed(ctx, "sole", claude_script(), %{holder: "external", quiet: true})
    list_thread(ctx, %{holder: nil, updated_at: 2, native_turn: "terminal-turn-2"})
    s = listing(s, {:ok, []})
    view = claude_options(s, row)

    request =
      request(s, "turn", %{
        "intent" => "continue",
        "task_id" => row["task_id"],
        "expected_rev" => row["revision"],
        "text" => "Never sent",
        "policy_revision" => view["policy_revision"],
        "permission_id" => hd(view["permissions"])["id"]
      })

    assert {:error, {:stale_revision, _}} = Service.call(s, request)
    refute File.exists?(Path.join(ctx.project, "sent"))
  end

  test "a message of another session starts no turn of a Claude session a terminal has open",
       ctx do
    {s, row} = claude_listed(ctx, "sole", claude_script())
    id = row["task_id"]
    assert {:ok, _} = claude_send(s, row, claude_options(s, row), "The owner's own")
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    ended(ctx, s, id)
    # A list older than the turn's own end can name the process that ran it.
    assert {:ok, []} = listed(ctx, %{@claude_id => :quiet}, -60)
    assert %{"holder" => "idle", "restriction" => nil} = detail(s, id)
    rested(ctx)
    assert {:ok, [^id]} = listed(ctx, %{@claude_id => :quiet}, 60)
    message = %{message_id: "message-asks", task_id: id, text: "Is it done?"}
    s = Map.put(s, :authorized?, fn -> true end)
    assert {:error, :held_elsewhere} = s |> listing(beside("idle")) |> Execution.message(message)
    assert {:error, :external_writer} = s |> listing(beside("busy")) |> Execution.message(message)
    assert length(sent(ctx)) == 1
  end

  # Who has this computer's Claude sessions open, as its list read so many
  # seconds from now says. Answers the sessions that moved.
  defp listed(ctx, live, seconds) do
    {:ok, rows} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(rows, &(&1.vendor == "claude"))
    op = {:catalog, {:holders, source, live, System.os_time(:second) + seconds}}
    MachineStore.operation(op, server: ctx.store)
  end

  # Fermix keeps the CLI loaded after a turn, at its prompt as a terminal's is.
  # The engine reads the real list here: it names that process and no other
  # until a terminal has the session too.
  test "a session Fermix keeps loaded is never locked by its own process, only by a terminal's",
       ctx do
    {s, %{"task_id" => id}} = ultracode_listed(ctx, nil)
    cli = Path.join(ctx.opts[:home], "claude")
    vendor = Keyword.put(s.opts[:vendor_opts], :find_executable, fn "claude" -> cli end)
    opts = s.opts |> Keyword.delete(:holds) |> Keyword.put(:vendor_opts, vendor)
    s = %{s | opts: opts}
    owners = &File.write!(Path.join(ctx.opts[:home], "owners"), &1)
    look = fn -> assert :ok = Shown.fresh("claude", [s], [store: s.store] ++ s.opts) end
    continue = %{"intent" => "continue"}

    assert {:ok, _} = ultracode_turn(s, id, continue)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    pid = loaded_owner(ctx, s, id)
    look.()
    assert %{"restriction" => nil, "holder" => "idle"} = row = detail(s, id)
    assert "turn" in row["allowed_actions"]
    assert {:ok, _} = ultracode_turn(s, id, continue)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert loaded_owner(ctx, s, id) == pid

    # A terminal opens it. The next Send goes nowhere, and the row says why.
    owners.("quiet")
    assert {:ok, _} = ultracode_turn(s, id, continue)
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000
    assert %{"failure" => "held_elsewhere", "restriction" => "held_elsewhere"} = detail(s, id)
    ended(ctx, s, id)
    assert length(sent(ctx)) == 2

    # The terminal closes, and the next Send loads the session afresh.
    owners.("sole")
    assert {:ok, [_]} = listed(ctx, %{}, 60)
    assert %{"restriction" => nil, "holder" => "idle"} = detail(s, id)
    assert {:ok, _} = ultracode_turn(s, id, continue)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    look.()
    assert %{"restriction" => nil, "holder" => "idle"} = detail(s, id)
    assert length(sent(ctx)) == 3
  end

  test "a terminal that opens a session Fermix keeps loaded takes it over: Fermix unloads its own",
       ctx do
    {s, %{"task_id" => id}} = ultracode_listed(ctx, nil)
    assert {:ok, _} = ultracode_turn(s, id, %{"intent" => "continue"})
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    pid = loaded_owner(ctx, s, id)
    ref = Process.monitor(pid)
    s = listing(s, beside("idle"))
    assert :ok = Shown.fresh("claude", [s], [store: s.store] ++ s.opts)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000
    seen_by_store(ctx.store, id)
    assert {:ok, [_]} = listed(ctx, %{@claude_id => :quiet}, 60)
    assert %{"restriction" => "held_elsewhere"} = detail(s, id)
  end

  # What an owner installs in a CLI for the sessions they run by hand stays out
  # of the ones Fermix runs, whose CLI says who started it (`Harness.Env.mark/0`).
  # Claude Code keeps what a file was before a turn changed it only where it is told to as it
  # starts (`ClaudeHost`).
  test "a turn tells Claude Code that Fermix started it, and to keep the files it changes",
       ctx do
    {s, %{"task_id" => id} = row} = claude_listed(ctx, "sole", claude_script())
    log = Path.join(ctx.opts[:home], "launches")
    LaunchRecord.install!(Path.join(ctx.opts[:home], "claude"), log)
    assert {:ok, _} = claude_send(s, row, claude_options(s, row), "Beside the terminal")
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000

    launches = LaunchRecord.launches(log)
    {turns, others} = Enum.split_with(launches, &(&1.args =~ "--replay-user-messages"))
    assert [_ | _] = turns
    assert Enum.all?(launches, &(&1.env["FERMIX_STARTED_CLI"] == "1"))
    keeps = & &1.env["CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING"]
    assert Enum.all?(turns, &(keeps.(&1) == "1"))
    assert Enum.all?(others, &is_nil(keeps.(&1)))
  end

  # A terminal's turn is in the session's file and not in the process Fermix
  # keeps, so the next Send loads the session afresh and asks the file again.
  test "a session that goes between a terminal and Fermix runs each time as it last ran", ctx do
    {s, %{"task_id" => id}} = ultracode_listed(ctx, nil)
    file = Path.join([ctx.opts[:home], "projects", "work", @claude_id <> ".jsonl"])
    log = Path.join(ctx.opts[:home], "launches")
    LaunchRecord.install!(Path.join(ctx.opts[:home], "claude"), log)
    resumed = fn -> for l <- LaunchRecord.launches(log), l.args =~ "--resume", do: l end

    for {flags, said} <- [off: "1", on: nil, off: "1"], reduce: [] do
      before ->
        turn = %{type: "user", uuid: Protocol.id(), sessionId: @claude_id, cwd: ctx.project}
        asked = Map.put(turn, :message, %{content: "asked"})
        ClaudeRequests.append!(file, [asked | ClaudeRequests.rows(flags)])

        assert {:ok, _} = ultracode_turn(s, id, %{"intent" => "continue"})
        assert_receive {:coding_activity, _, ^id, :completed}, 15_000
        ClaudeRequests.append!(file, ClaudeRequests.rows(flags, "sdk"))

        launches = resumed.()
        assert [%{env: env}] = launches -- before
        assert env["DISABLE_TELEMETRY"] == said
        launches
    end
  end

  test "a turn runs with what the owner chose, whatever the terminal ran the session with", ctx do
    script = claude_script(~S(printf '%s\n' "$@" > launched))
    script = String.replace(script, ~S("default"), ~S("acceptEdits"))
    {s, %{"task_id" => id} = row} = claude_listed(ctx, "sole", script)
    history = Path.join([ctx.opts[:home], "projects", "work", @claude_id <> ".jsonl"])
    seen = %{holder: "idle", updated_at: 2, source_path: history, native_turn: "terminal-turn"}
    list_thread(ctx, seen)
    prompt = %{type: "user", uuid: "terminal-turn", sessionId: @claude_id, cwd: ctx.project}

    asked =
      Map.merge(prompt, %{permissionMode: "bypassPermissions", message: %{content: "asked"}})

    File.write!(history, Jason.encode!(asked) <> "\n")
    assert %{"observed_policy" => %{"label" => "Bypass permissions"}} = detail(s, id)

    view = claude_options(s, row)
    refute inspect(view) =~ "ypass"
    edits = Enum.find(view["permissions"], &(&1["label"] == "Accept edits"))

    assert {:ok, _} =
             claude_send(s, row, %{view | "permissions" => [edits]}, "Beside the terminal")

    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    launched = ctx.project |> Path.join("launched") |> File.read!()
    assert launched =~ "--permission-mode\nacceptEdits\n"
    refute launched =~ "ypass"
    refute Map.has_key?(detail(s, id), "observed_policy")
  end

  test "a Claude session a terminal works in offers notify and refuses a turn", ctx do
    hold = %{holder: "external", quiet: false}
    {s, row} = claude_listed(ctx, "other", claude_script(), hold)
    assert %{"activity" => "open_elsewhere", "restriction" => "external_writer"} = row
    assert row["allowed_actions"] == ~w(open history notify fork)
    view = claude_options(s, row)
    assert {:error, :external_writer} = claude_send(s, row, view, "Never sent")
    refute File.exists?(Path.join(ctx.project, "sent"))
  end

  test "a new session starts in a folder where another app works in one, which itself takes no turn",
       ctx do
    s = ctx.phone
    {start, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    {:ok, rows} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(rows, &(&1.vendor == "claude"))
    {:ok, folder} = Folders.folder(ctx.project, source, ctx.opts)
    fields = %{native_id: "outside", agent: "claude", source: "cli", holder: "external"}
    record = Map.merge(folder, Map.merge(fields, %{quiet: false, updated_at: 1}))
    page = {:catalog, {:page, source, [record], nil, :complete}}
    assert {:ok, 1} = MachineStore.operation(page, server: ctx.store)

    assert %{"rows" => [%{"activity" => "open_elsewhere"} = outside]} =
             send!(s, request(s, "list"))

    view = %{"policy_revision" => "policy", "permissions" => [%{"id" => "manual"}]}
    assert {:error, :external_writer} = claude_send(s, outside, view, "Never sent")

    assert %{"task_id" => id} = send!(s, start)
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000

    # Nor does the turn Fermix runs there keep another out.
    s = %{s | opts: Keyword.put(s.opts, :total_memory_bytes, 8 * 1024 ** 3)}
    beside = %{start | "request_id" => "second", "agent" => "claude"}
    assert %{"task_id" => second} = send!(s, beside)
    assert_receive {:coding_activity, _, ^second, :needs_input}, 15_000
    assert %{"activity" => "needs_answer"} = detail(s, id)
  end

  # A Codex CLI on the real path: the account check, the settings probe and
  # a turn, each over its own app-server, which stays up after its turn as
  # Codex's does until Fermix unloads it. Each start is counted in
  # `app-servers`. In Plan it writes one. The turn that carries it out runs
  # for as long as its home holds `hold`, and the process with an unanswered
  # plan for as long as it holds `stays`, where that was there.
  defp codex_cli do
    ~S"""
    #!/bin/sh
    set -eu
    if [ "$1" = --version ]; then echo 'codex-cli 0.177.4'; exit 0; fi
    [ "$1" = app-server ]
    printf 'started\n' >> "$HOME/app-servers"
    thread=codex-thread
    completed() {
      printf '{"method":"turn/completed","params":{"threadId":"%s","turn":{"id":"turn-%s","status":"completed"}}}\n' "$thread" "$1"
    }
    item() {
      printf '{"method":"item/completed","params":{"threadId":"codex-thread","turnId":"turn-%s","item":%s}}\n' "$1" "$2"
    }
    until_gone() {
      n=0
      while [ -f "$HOME/$1" ]; do
        n=$((n + 1))
        [ "$n" -le 1200 ] || exit 1
        sleep 0.05
      done
    }
    while IFS= read -r line; do
      id=$(printf '%s\n' "$line" | sed -n 's/^.*"id":\([0-9][0-9]*\).*$/\1/p')
      case "$line" in
        *'"method":"initialized"'*) ;;
        *'"method":"initialize"'*)
          printf '{"id":%s,"result":{"userAgent":"fermix/0.177.4"}}\n' "$id" ;;
        *'"method":"account/read"'*)
          printf '{"id":%s,"result":{"account":{"type":"apiKey"}}}\n' "$id" ;;
        *'"method":"config/read"'*)
          printf '{"id":%s,"result":{"config":{"model":"gpt","approval_policy":"on-request","sandbox_mode":"read-only","approvals_reviewer":"user"}}}\n' "$id" ;;
        *'"method":"configRequirements/read"'*)
          printf '{"id":%s,"result":{"requirements":null}}\n' "$id" ;;
        *'"method":"model/list"'*)
          printf '{"id":%s,"result":{"data":[{"model":"gpt","displayName":"GPT","supportedReasoningEfforts":[],"isDefault":true}],"nextCursor":null}}\n' "$id" ;;
        *'"method":"skills/list"'*)
          printf '{"id":%s,"result":{"data":[{"cwd":"/","errors":[],"skills":[{"name":"orchard","description":"Count the crates","enabled":true,"path":"%s/SKILL.md","scope":"user"}]}]}}\n' "$id" "$HOME" ;;
        *'"method":"collaborationMode/list"'*)
          printf '{"id":%s,"result":{"data":[{"name":"Plan","mode":"plan"},{"name":"Default","mode":"default"}]}}\n' "$id" ;;
        *'"method":"thread/list"'*)
          printf '{"id":%s,"result":{"data":[{"id":"codex-thread","cwd":"%s","modelProvider":"openai"}]}}\n' "$id" "$(cat "$HOME/thread-cwd")" ;;
        *'"method":"thread/read"'*)
          printf '{"id":%s,"result":{"thread":{"id":"codex-thread","historyMode":"paginated","status":{"type":"notLoaded"}}}}\n' "$id" ;;
        *'"method":"thread/items/list"'*)
          printf '{"id":%s,"result":%s}\n' "$id" "$(cat "$HOME/items")" ;;
        *'"method":"thread/revert"'*)
          printf '%s\n' "$line" >> "$PWD/sent"
          if [ -e "$HOME/refuses" ]; then
            printf '{"id":%s,"error":{"code":-32600,"message":"That turn is gone."}}\n' "$id"
          else
            printf '{"id":%s,"result":{"thread":{"id":"codex-thread"}}}\n' "$id"
          fi ;;
        *'"method":"thread/start"'*|*'"method":"thread/resume"'*|*'"method":"thread/fork"'*)
          case "$line" in
            *'"method":"thread/start"'*) fresh=1 ;;
            *'"method":"thread/fork"'*) fresh=; thread=codex-copy; printf '%s\n' "$line" >> "$PWD/sent" ;;
            *) fresh= ;;
          esac
          printf '%s' "$PWD" > "$HOME/thread-cwd"
          printf '{"id":%s,"result":{"thread":{"id":"'"$thread"'","forkedFromId":"codex-thread"},"cwd":"%s","approvalPolicy":"on-request","approvalsReviewer":"user","sandbox":{"type":"readOnly"},"model":"gpt","modelProvider":"openai"}}\n' "$id" "$PWD" ;;
        *'"method":"thread/name/set"'*)
          printf '%s\n' "$line" >> "$HOME/names"
          printf '{"id":%s,"result":{}}\n' "$id"
          if [ -n "${held:-}" ]; then completed "$held"; held=; fi
          if [ -n "${planned:-}" ] && [ -f "$HOME/stays" ]; then until_gone stays; exit 0; fi ;;
        *'"method":"thread/compact/start"'*)
          printf '%s\n' "$line" >> "$PWD/sent"
          printf '{"id":%s,"result":{}}\n' "$id"
          printf '{"method":"turn/started","params":{"threadId":"codex-thread","turn":{"id":"turn-%s"}}}\n' "$id"
          for said in item/started item/completed; do
            printf '{"method":"%s","params":{"threadId":"codex-thread","turnId":"turn-%s","item":{"id":"cmp-1","type":"contextCompaction"}}}\n' "$said" "$id"
          done
          completed "$id" ;;
        *'"method":"turn/start"'*)
          printf '%s\n' "$line" >> "$PWD/sent"
          printf '{"id":%s,"result":{"turn":{"id":"turn-%s"}}}\n' "$id" "$id"
          case "$line" in
            *'"mode":"plan"'*)
              planned=1
              item "$id" '{"id":"plan-1","type":"plan","text":"Prune the north row first."}' ;;
            *'"text":"Implement the plan."'*)
              item "$id" '{"id":"words-2","type":"userMessage","content":[{"type":"text","text":"Implement the plan."}]}'
              item "$id" '{"id":"said-2","type":"agentMessage","text":"The north row is pruned."}'
              until_gone hold ;;
          esac
          # A new thread's first turn outlasts the answer to its name, as a model's turn does.
          if [ -n "${fresh:-}" ]; then held=$id; fresh=; else completed "$id"; fi
          case "$line" in *'"text":"New: '*) echo '{"method":"skills/changed","params":{}}' ;; esac ;;
        *) printf '%s\n' "$line" >> "$HOME/unexpected" ;;
      esac
    done
    """
  end

  # That CLI, installed as the only Codex a client finds.
  defp codex_vendor(ctx) do
    host = ctx.opts[:home]
    cli = Path.join(host, "codex")
    File.write!(cli, codex_cli())
    File.chmod!(cli, 0o700)

    [
      worker: ctx.opts[:worker],
      home: host,
      user: "fixture",
      path: "/bin:/usr/bin",
      codex_home: Path.join(host, "codex-state"),
      find_executable: fn name ->
        file = Path.join(host, name)
        if File.exists?(file), do: file
      end
    ]
  end

  # Client `s` with that CLI installed, so a rename reaches the session's
  # own Codex thread (`Rename`), which records it in `names`.
  defp naming(s, ctx), do: %{s | opts: Keyword.put(s.opts, :vendor_opts, codex_vendor(ctx))}

  defp names(ctx),
    do: read_requests(ctx.opts[:home], "names") |> Enum.map(& &1["params"])

  # The client with that CLI installed, every check and probe run for real.
  defp codex_client(ctx) do
    vendor = codex_vendor(ctx)

    opts =
      ctx.opts
      |> Keyword.delete(:prepare)
      |> Keyword.merge(vendor_opts: vendor, check: &Host.check/2)

    %{ctx.phone | opts: opts}
  end

  defp app_servers(ctx), do: ctx.opts[:home] |> Path.join("app-servers") |> File.read!()

  # The checks run in the CLI's home, and the turn in the project's folder.
  test "a turn tells Codex that Fermix started it", ctx do
    s = codex_client(ctx)
    log = Path.join(ctx.opts[:home], "launches")
    LaunchRecord.install!(Path.join(ctx.opts[:home], "codex"), log)
    {start, grant} = draft(s)
    send!(s, grant)
    view = send!(s, request(s, "options", Map.take(start, ~w(agent folder_id))))

    choice = %{
      "policy_revision" => view["policy_revision"],
      "permission_id" => hd(view["permissions"])["id"]
    }

    assert %{"task_id" => id} = send!(s, Map.merge(start, choice))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000

    launches = LaunchRecord.launches(log)
    folder = Path.basename(ctx.project)

    assert [%{args: "app-server" <> _}] =
             Enum.filter(launches, &(Path.basename(&1.cwd) == folder))

    assert Enum.all?(launches, &(&1.env["FERMIX_STARTED_CLI"] == "1"))
  end

  test "a Codex session kept loaded after its turn answers options and a check from the facts it runs with",
       ctx do
    s = codex_client(ctx)
    {start, grant} = draft(s)
    send!(s, grant)
    fields = Map.take(start, ~w(agent folder_id))
    view = send!(s, request(s, "options", fields))

    choice = %{
      "policy_revision" => view["policy_revision"],
      "permission_id" => hd(view["permissions"])["id"]
    }

    assert %{"task_id" => id} = send!(s, Map.merge(start, choice))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert [{pid, _}] = Registry.lookup(ctx.opts[:active], {s.home, s.executor_id, s.owner, id})
    # The owner publishes the outcome before it takes its idle value: sync on it first.
    assert %{rest: {:idle, _}} = :sys.get_state(pid)

    assert [%{"threadId" => "codex-thread", "name" => "one confidential instruction"}] =
             names(ctx)

    before = app_servers(ctx)

    kept = send!(s, request(s, "options", Map.put(fields, "task_id", id)))
    assert {:ok, %{"ready" => true}} = Service.call(s, request(s, "check", %{"agent" => "codex"}))
    # Each read checked the account once, and no settings probe ran beside the kept session.
    assert app_servers(ctx) == before <> "started\nstarted\n"

    follow = %{
      "intent" => "continue",
      "task_id" => id,
      "expected_rev" => detail(s, id)["revision"],
      "text" => "Next step",
      "policy_revision" => kept["policy_revision"],
      "permission_id" => hd(kept["permissions"])["id"]
    }

    assert %{"task_id" => ^id} = send!(s, request(s, "turn", follow))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert length(read_requests(ctx.project, "sent")) == 2
    # The Send checked the account once more and ran in the kept process.
    assert app_servers(ctx) == before <> String.duplicate("started\n", 3)
    refute File.exists?(Path.join(ctx.opts[:home], "unexpected"))
  end

  test "a Codex session is shortened at Codex's own request, in the process that is kept", ctx do
    s = codex_client(ctx)
    {start, grant} = draft(s)
    send!(s, grant)
    view = send!(s, request(s, "options", Map.take(start, ~w(agent folder_id))))
    policy = &Map.take(&1, ["policy_revision"])
    choice = Map.merge(policy.(view), permission(view, "Read-only · You"))
    assert %{"task_id" => id} = send!(s, Map.merge(start, choice))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    pid = loaded_owner(ctx, s, id)

    for intent <- ["compact", "continue"] do
      fields = %{"intent" => intent, "task_id" => id}
      fields = Map.put(fields, "expected_rev", detail(s, id)["revision"])
      fields = if intent == "continue", do: Map.put(fields, "text", "Next step"), else: fields

      kept =
        send!(
          s,
          request(s, "options", %{
            "task_id" => id,
            "agent" => "codex",
            "folder_id" => start["folder_id"]
          })
        )

      assert %{"task_id" => ^id} = send!(s, request(s, "turn", Map.merge(fields, policy.(kept))))
      assert_receive {:coding_activity, _, ^id, :completed}, 15_000
      assert loaded_owner(ctx, s, id) == pid
      # Codex has a turn for it, as for any message.
      [newest | _] = send!(s, request(s, "details", %{"task_id" => id}))["turns"]
      assert %{"intent" => ^intent, "status" => "completed", "turn_ref" => ref} = newest
      assert is_binary(ref)
    end

    assert [
             %{"method" => "turn/start"},
             %{"method" => "thread/compact/start", "params" => %{"threadId" => "codex-thread"}},
             %{"method" => "turn/start"}
           ] = read_requests(ctx.project, "sent")

    refute File.exists?(Path.join(ctx.opts[:home], "unexpected"))
  end

  # A Codex session with one turn behind it, and the turns that Codex then says it holds.
  defp codex_told(ctx, messages) do
    s = codex_client(ctx)
    s = update_in(s.opts[:vendor_opts], &Keyword.merge(&1, CodexReaders.start!()))
    {start, grant} = draft(s)
    send!(s, grant)
    view = send!(s, request(s, "options", Map.take(start, ~w(agent folder_id))))
    choice = Map.take(view, ["policy_revision"])
    choice = Map.merge(choice, permission(view, "Read-only · You"))
    assert %{"task_id" => id} = send!(s, Map.merge(start, choice))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000

    items =
      for {turn, item} <- Enum.reverse(messages) do
        content = [%{type: "text", text: "Count the crates"}]
        %{turnId: turn, item: %{type: "userMessage", id: item, content: content}}
      end

    page = %{data: items, nextCursor: nil, backwardsCursor: "newest"}
    File.write!(Path.join(ctx.opts[:home], "items"), Jason.encode!(page))
    {s, id, Map.take(start, ["folder_id"])}
  end

  # A Send of that session which goes back to the message `item`, with what its menu has.
  defp codex_back(s, {id, folder}, intent, item) do
    fields = Map.merge(folder, %{"task_id" => id, "agent" => "codex"})
    view = send!(s, request(s, "options", fields))

    turn = %{
      "intent" => intent,
      "task_id" => id,
      "expected_rev" => detail(s, id)["revision"],
      "text" => "Next step",
      "before_item_id" => item,
      "policy_revision" => view["policy_revision"]
    }

    Service.call(s, request(s, "turn", turn))
  end

  # Codex takes a thread back at any time, so the process that is at rest in it does.
  test "a Codex session goes back in the process that is kept, and then takes the message", ctx do
    {s, id, folder} = codex_told(ctx, [{"turn-7", "item-1"}, {"turn-8", "item-2"}])
    pid = loaded_owner(ctx, s, id)

    for {item, turn} <- [{"item-2", "turn-8"}, {"item-1", "turn-7"}] do
      SafeRm.rm!(Path.join(ctx.project, "sent"))
      assert {:ok, %{"task_id" => ^id}} = codex_back(s, {id, folder}, "continue", item)
      assert_receive {:coding_activity, _, ^id, :completed}, 15_000
      assert loaded_owner(ctx, s, id) == pid
      assert [back, sent] = read_requests(ctx.project, "sent")
      place = %{"threadId" => "codex-thread", "beforeTurnId" => turn}
      assert %{"method" => "thread/revert", "params" => ^place} = back
      assert %{"method" => "turn/start", "params" => %{"input" => [said]}} = sent
      assert %{"text" => "Next step"} = said
    end

    assert {:error, :rewind_unavailable} = codex_back(s, {id, folder}, "continue", "item-9")
    refute File.exists?(Path.join(ctx.opts[:home], "unexpected"))
  end

  test "a Codex session that does not go back is sent nothing, and says why", ctx do
    {s, id, folder} = codex_told(ctx, [{"turn-7", "item-1"}])
    SafeRm.rm!(Path.join(ctx.project, "sent"))
    File.write!(Path.join(ctx.opts[:home], "refuses"), "")
    assert {:ok, _} = codex_back(s, {id, folder}, "continue", "item-1")
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000
    assert [%{"method" => "thread/revert"}] = read_requests(ctx.project, "sent")
    view = detail(s, id)
    assert WireSchema.errors(view, WireSchema.ref("coding_open_result"), @schema) == []
    assert %{"failure" => "not_rewound", "vendor_message" => "That turn is gone."} = view

    assert view["failure_message"] ==
             "The session did not go back to that message, so yours was not sent. The session is as it was."
  end

  test "a copy of a Codex session is made from before the message, and then takes it", ctx do
    {s, id, folder} = codex_told(ctx, [{"turn-7", "item-1"}, {"turn-8", "item-2"}])
    SafeRm.rm!(Path.join(ctx.project, "sent"))
    assert {:ok, %{"task_id" => fork}} = codex_back(s, {id, folder}, "fork", "item-2")
    refute fork == id
    assert_receive {:coding_activity, _, ^fork, :completed}, 15_000
    assert [copied, sent] = read_requests(ctx.project, "sent")
    place = %{"threadId" => "codex-thread", "beforeTurnId" => "turn-8"}
    assert %{"method" => "thread/fork", "params" => asked} = copied
    assert Map.take(asked, Map.keys(place)) == place
    assert %{"method" => "turn/start", "params" => %{"threadId" => "codex-copy"}} = sent
  end

  # In Codex's own screen a skill is written `$name`, and what Codex is sent is the skill.
  test "a message written with a skill has it beside its words for Codex, in a kept session too",
       ctx do
    s = ctx |> codex_client() |> reported()
    path = Path.join(ctx.opts[:home], "SKILL.md")
    File.write!(path, "Count the crates")
    {start, grant} = draft(s)
    send!(s, grant)
    fields = Map.take(start, ~w(agent folder_id))

    assert %{"commands" => [skill]} = send!(s, request(s, "commands", fields))
    assert %{"name" => "orchard", "kind" => "skill", "source" => "user"} = skill
    assert %{"insert" => "$orchard ", "description" => "Count the crates"} = skill
    refute Jason.encode!(skill) =~ "SKILL.md"

    view = send!(s, request(s, "options", fields))
    policy = &Map.take(&1, ["policy_revision"])
    choice = Map.merge(policy.(view), permission(view, "Read-only · You"))
    written = %{"text" => "$orchard count", "command_id" => skill["id"]}
    assert %{"task_id" => id} = send!(s, start |> Map.merge(choice) |> Map.merge(written))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    pid = loaded_owner(ctx, s, id)
    of = Map.put(fields, "task_id", id)

    follow = fn more ->
      kept = policy.(send!(s, request(s, "options", of)))
      at = %{"intent" => "continue", "task_id" => id, "expected_rev" => detail(s, id)["revision"]}
      Service.call(s, request(s, "turn", at |> Map.merge(kept) |> Map.merge(more)))
    end

    assert {:error, :command_unavailable} = follow.(%{written | "command_id" => "no-such-skill"})

    # The words are as they were written, and one that names the skill no more is words alone.
    for text <- ["Count", "New: $orchard"] do
      assert {:ok, _} = follow.(%{written | "text" => text})
      assert_receive {:coding_activity, _, ^id, :completed}, 15_000
      assert loaded_owner(ctx, s, id) == pid
    end

    beside = %{"type" => "skill", "name" => "orchard", "path" => path}
    asked = &%{"type" => "text", "text" => &1, "text_elements" => []}

    assert Enum.map(read_requests(ctx.project, "sent"), & &1["params"]["input"]) ==
             [
               [asked.("$orchard count"), beside],
               [asked.("Count")],
               [asked.("New: $orchard"), beside]
             ]

    # Codex says after the last that its skills are others, and the session rests as it did.
    folder = fields["folder_id"]
    assert_receive {:reported, ^folder}, 15_000
    assert loaded_owner(ctx, s, id) == pid
    refute File.exists?(Path.join(ctx.opts[:home], "unexpected"))
  end

  # A Codex session started in Plan, whose first turn wrote a plan and waits for its answer.
  defp codex_planned(ctx) do
    s = codex_client(ctx)
    {start, grant} = draft(s)
    send!(s, grant)
    view = send!(s, request(s, "options", Map.take(start, ~w(agent folder_id))))
    choice = permission(view, "Plan · Read-only · You")
    choice = Map.put(choice, "policy_revision", view["policy_revision"])
    assert %{"task_id" => id} = send!(s, Map.merge(start, choice))
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    {s, id, start["folder_id"]}
  end

  defp answer_plan(s, id, label) do
    assert %{"pending" => [card], "revision" => rev} = detail(s, id)
    assert %{"kind" => "plan", "title" => "Review the plan", "item_id" => "plan-1"} = card
    assert card["detail"] == "Prune the north row first."
    choice = Enum.find(card["choices"], &(&1["label"] == label))

    attrs = %{
      "task_id" => id,
      "turn_id" => card["turn_id"] || detail(s, id)["active_turn_id"],
      "expected_rev" => rev,
      "decision_id" => card["decision_id"],
      "digest" => card["digest"],
      "choice_id" => choice["id"]
    }

    assert %{"accepted" => true} = send!(s, request(s, "answer", attrs))
  end

  # A Send with the choices the session's menu has selected.
  defp codex_follow(s, id, folder) do
    fields = %{"task_id" => id, "agent" => "codex", "folder_id" => folder}
    view = send!(s, request(s, "options", fields))

    follow = %{
      "intent" => "continue",
      "task_id" => id,
      "expected_rev" => detail(s, id)["revision"],
      "text" => "Next step",
      "policy_revision" => view["policy_revision"]
    }

    assert %{"task_id" => ^id} = send!(s, request(s, "turn", follow))
  end

  # The mode and the words of each message that Codex was sent.
  defp codex_sent(ctx) do
    for %{"method" => "turn/start", "params" => sent} <- read_requests(ctx.project, "sent") do
      assert %{"model" => "gpt", "developer_instructions" => nil} =
               sent["collaborationMode"]["settings"]

      {sent["collaborationMode"]["mode"], List.last(sent["input"])["text"]}
    end
  end

  test "the yes to a Codex plan carries it out in the same turn, and the session is in Default",
       ctx do
    hold = Path.join(ctx.opts[:home], "hold")
    File.write!(hold, "")
    index = {:index, ctx.phone.home, ctx.phone.owner}
    {:ok, _} = Registry.register(ctx.opts[:registry], index, :desktop)
    {s, id, folder} = codex_planned(ctx)
    answer_plan(s, id, "Approve plan")
    progressed(id, 4)
    asked = "one confidential instruction"
    assert codex_sent(ctx) == [{"plan", asked}, {"default", "Implement the plan."}]

    # Nobody typed the words Codex was sent, and they are not shown as the owner's.
    live = send!(s, request(s, "live", %{"task_id" => id, "after_seq" => 0}))["items"]
    assert [%{"kind" => "user", "text" => ^asked} = words, plan, approved, done] = live
    assert words["from"] == nil and plan["item_id"] == "plan-1"
    assert %{"text" => "Implement the plan.", "from" => from} = approved
    assert %{"title" => "Plan approved", "kind" => "notice"} = from
    assert done["text"] == "The north row is pruned."
    SafeRm.rm!(hold)
    # Told to each of the two kinds of app this test listens as.
    for _ <- 1..2, do: assert_receive({:coding_activity, _, ^id, :completed}, 15_000)

    # Two turns of Codex's, and one of Fermix's. Each of the two is known as it.
    natives = for %{"id" => n} <- read_requests(ctx.project, "sent"), do: "turn-#{n}"
    [_first, last] = refs = Enum.map(natives, &Segments.reference(id, &1))
    assert [%{"status" => "completed", "turn_ref" => ^last}] = turns(s, id)
    asked_for = for ref <- refs, do: %{turn_ref: ref, model: nil}
    known = {:catalog, {:turns, %{task_id: id, agent: "codex"}, asked_for}}
    assert {:ok, [planned, carried]} = MachineStore.operation(known, server: ctx.store)
    assert planned.status == "completed" and carried.status == "completed"
    assert %{"mode" => "read-only"} = detail(s, id)

    # What comes next is in Default, in the process that carried the plan out.
    pid = loaded_owner(ctx, s, id)
    codex_follow(s, id, folder)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert loaded_owner(ctx, s, id) == pid
    assert {"default", "Next step"} = List.last(codex_sent(ctx))
    refute File.exists?(Path.join(ctx.opts[:home], "unexpected"))
  end

  test "a Codex plan that is kept on ends its turn, and the session stays in Plan", ctx do
    {s, id, folder} = codex_planned(ctx)
    answer_plan(s, id, "Keep planning")
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert [%{"status" => "completed"}] = turns(s, id)
    assert [{"plan", _}] = codex_sent(ctx)

    pid = loaded_owner(ctx, s, id)
    codex_follow(s, id, folder)
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert [{"plan", _}, {"plan", "Next step"}] = codex_sent(ctx)
    assert [{^pid, _}] = Registry.lookup(ctx.opts[:active], {s.home, s.executor_id, s.owner, id})

    # Stopped while its plan waits: Codex has ended its turn, and is told nothing.
    %{"active_turn_id" => turn, "revision" => rev} = detail(s, id)
    stop = %{"task_id" => id, "turn_id" => turn, "expected_rev" => rev}
    assert %{} = send!(s, request(s, "cancel", stop))
    assert_receive {:coding_activity, _, ^id, :interrupted}, 15_000
    assert %{"pending" => []} = detail(s, id)
    assert ["stopped", "completed"] = Enum.map(turns(s, id), & &1["status"])
    assert length(codex_sent(ctx)) == 2
    refute File.exists?(Path.join(ctx.opts[:home], "unexpected"))
  end

  # Its turn is complete, and only the question of the plan goes with it.
  test "a Codex that ends while its plan waits leaves a complete turn", ctx do
    stays = Path.join(ctx.opts[:home], "stays")
    File.write!(stays, "")
    {s, id, _folder} = codex_planned(ctx)
    assert %{"pending" => [_plan]} = detail(s, id)
    SafeRm.rm!(stays)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert %{"pending" => []} = detail(s, id)
    assert [%{"status" => "completed", "failure" => nil}] = turns(s, id)
  end

  defp turns(s, id), do: send!(s, request(s, "details", %{"task_id" => id}))["turns"]

  # The folder's Git state is shown, never acted on: a read that lands after
  # the app opened the session changes its row and keeps its revision, so
  # its pages and a follow-up carry the revision the open answered.
  test "a Git state read after an open keeps the revision the open answered", ctx do
    s = codex_client(ctx)
    git(ctx.project, ~w(init -q))
    File.write!(Path.join(ctx.project, "crates.md"), "Four crates.\n")
    git(ctx.project, ~w(add -- crates.md))
    who = ~w(-c user.name=Fixture -c user.email=test@example.invalid)
    git(ctx.project, who ++ ~w(commit -qm initial))
    {start, grant} = draft(s)
    send!(s, grant)
    fields = Map.take(start, ~w(agent folder_id))
    view = send!(s, request(s, "options", fields))

    choice =
      Map.take(view, ~w(policy_revision))
      |> Map.put("permission_id", hd(view["permissions"])["id"])

    assert %{"task_id" => id} = send!(s, Map.merge(start, choice))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000

    opened = detail(s, id)
    File.write!(Path.join(ctx.project, "ladders.md"), "Two ladders.\n")
    # A list waits for a read that starts after it, which keeps the state.
    assert %{"total" => %{"files" => listed}} =
             send!(s, request(s, "changed_files", %{"task_id" => id}))

    assert %{"revision" => revision, "git" => %{"changed" => ^listed}} = detail(s, id)
    assert revision == opened["revision"]
    kept = send!(s, request(s, "options", Map.put(fields, "task_id", id)))

    follow = %{
      "intent" => "continue",
      "task_id" => id,
      "expected_rev" => opened["revision"],
      "text" => "Next step",
      "policy_revision" => kept["policy_revision"],
      "permission_id" => hd(kept["permissions"])["id"]
    }

    assert %{"task_id" => ^id} = send!(s, request(s, "turn", follow))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
  end

  # A finish notification follows a turn another app runs, so it is offered
  # and taken only while that app works in the session, whatever the
  # transcript's last turn looks like.
  test "a Claude session another app holds at its prompt has no live turn to follow", ctx do
    s = ctx.phone
    {_, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    {:ok, rows} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(rows, &(&1.vendor == "claude"))
    {:ok, folder} = Folders.folder(ctx.project, source, ctx.opts)
    profile = Path.join(ctx.opts[:os_home], "claude-profile")
    native = "70000000-0000-4000-8000-0000000000c3"
    path = Path.join([profile, "projects", "work", native <> ".jsonl"])
    File.mkdir_p!(Path.dirname(path))
    asked = %{type: "user", sessionId: native, uuid: "u1", cwd: folder.cwd}

    File.write!(path, [
      Jason.encode!(Map.put(asked, :message, %{content: "Fix the rounding"})),
      "\n"
    ])

    fields = %{native_id: native, agent: "claude", source: "cli", holder: "external"}

    record =
      Map.merge(folder, Map.merge(fields, %{quiet: true, updated_at: 1, source_path: path}))

    page = {:catalog, {:page, source, [record], nil, :complete}}
    assert {:ok, 1} = MachineStore.operation(page, server: ctx.store)
    s = %{s | opts: Keyword.put(s.opts, :vendor_opts, claude_config_dir: profile)}
    assert %{"rows" => [%{"task_id" => id} = row]} = send!(s, request(s, "list"))
    refute "notify" in row["allowed_actions"]

    notify =
      &request(s, "notify", %{
        "task_id" => id,
        "expected_rev" => &1,
        "notify_when_finished" => true
      })

    assert {:error, :no_live_external_turn} = Service.call(s, notify.(row["revision"]))

    # The same transcript, the other app working in it.
    busy = {:catalog, {:delta, source, [%{record | quiet: false, updated_at: 2}]}}
    assert {:ok, 1} = MachineStore.operation(busy, server: ctx.store)

    assert %{"revision" => rev, "allowed_actions" => actions} =
             send!(s, request(s, "open", %{"task_id" => id}))

    assert "notify" in actions
    assert {:ok, %{"armed" => true}} = Service.call(s, notify.(rev))
  end

  # Every reply these tests read holds to the schema of its request's result.
  defp send!(s, %{"type" => "coding_" <> op} = request) do
    assert {:ok, reply} = Service.call(s, request)
    name = "coding_#{op}_result"
    assert WireSchema.errors(reply, WireSchema.ref(name), @schema) == [], name
    reply
  end

  # Claude Code reports a helper the stop of the last turn took with it, in
  # a turn of its own, as soon as the session reopens.
  test "a turn Claude starts on its own as a session reopens shows, and the prompt follows it",
       ctx do
    init =
      ~S(printf '{"type":"system","subtype":"init","session_id":"SID","cwd":"%s","permissionMode":"default","model":"m"}\n' "$PWD")

    reported =
      Enum.join(
        [
          init,
          ~S(echo '{"type":"assistant","session_id":"SID","message":{"content":[{"type":"text","text":"unasked"}]}}'),
          ~S(echo '{"type":"result","subtype":"success","session_id":"SID","is_error":false}')
        ],
        "\n"
      )

    {s, id} = claude_resume(ctx, "sole", [], %{}, claude_script(reported, init))
    assert_receive {:coding_activity, _, ^id, status} when status in [:failed, :completed], 15_000
    assert status == :completed, inspect(detail(s, id)["failure"])

    assert [%{"message" => %{"content" => [%{"text" => "Private follow-up"}]}}] =
             read_requests(ctx.project, "sent")
  end

  test "a Codex session another app has open refuses a turn at once, at work there or not",
       ctx do
    s = %{ctx.phone | opts: Keyword.put(ctx.opts, :prepare, &renewing_driver/3)}
    {start, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    assert {:ok, %{"task_id" => id}} = Service.call(s, start)
    failed_once_running!(id)
    assert {:ok, %{"ready" => true}} = Service.call(s, request(s, "check", %{"agent" => "codex"}))
    {:ok, rows} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(rows, &(&1.vendor == "codex"))
    at = System.os_time(:second) + 60

    held = fn live ->
      op = {:catalog, {:holders, source, live, at}}
      assert {:ok, [_]} = MachineStore.operation(op, server: ctx.store)
    end

    resume = fn r ->
      fields = %{"intent" => "continue", "text" => "Go on", "task_id" => id}
      fields = Map.put(fields, "expected_rev", detail(s, id)["revision"])
      Service.call(s, %{request(s, "turn", fields) | "request_id" => r})
    end

    ended(ctx, s, id)
    held.(%{"same-native" => :working})
    assert %{"restriction" => "external_writer"} = row = detail(s, id)
    assert row["allowed_actions"] == ~w(open history notify fork)
    assert {:error, :external_writer} = resume.("busy")

    held.(%{"same-native" => :quiet})
    assert %{"restriction" => "held_elsewhere", "activity" => "idle"} = row = detail(s, id)
    assert row["allowed_actions"] == ~w(open history fork update forget)
    assert {:error, :held_elsewhere} = resume.("open")

    # The owner may type there at any time, so a message waits too.
    message = %{message_id: "message-asks", task_id: id, text: "Is it done?"}
    assert {:error, :held_elsewhere} = Execution.message(s, message)

    held.(%{})
    assert {:ok, _} = resume.("free")
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
  end

  test "a turn Codex refuses, since another app took the session, says so until that app lets go",
       ctx do
    s = %{ctx.phone | opts: Keyword.put(ctx.opts, :prepare, &renewing_driver/3)}
    {start, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    assert {:ok, %{"task_id" => id}} = Service.call(s, start)
    failed_once_running!(id)
    assert {:ok, %{"ready" => true}} = Service.call(s, request(s, "check", %{"agent" => "codex"}))

    script = ~S"""
    set -eu
    IFS= read -r init
    echo '{"id":1,"result":{"userAgent":"fermix/0.177.4"}}'
    IFS= read -r initialized
    IFS= read -r start
    echo '{"id":2,"error":{"code":-32600,"message":"thread same-native already has an active writer"}}'
    if IFS= read -r input; then printf 'unexpected' >> sent; fi
    """

    prepare = fn task, _, _ ->
      {:ok,
       %{
         program: "/bin/sh",
         launch: CodingDriver.stays_up(),
         driver: "codex",
         extra_folders: [],
         argv: ["-c", script],
         cwd: task.cwd,
         env: %{}
       }}
    end

    s = %{s | opts: Keyword.put(s.opts, :prepare, prepare)}

    resume =
      request(s, "turn", %{
        "intent" => "continue",
        "text" => "Never delivered",
        "task_id" => id,
        "expected_rev" => detail(s, id)["revision"]
      })

    assert {:ok, _} = Service.call(s, resume)
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000
    ended(ctx, s, id)

    held = %{
      "holder" => "external",
      "failure" => "held_elsewhere",
      "restriction" => "held_elsewhere",
      "activity" => "idle"
    }

    assert ^held = Map.take(detail(s, id), Map.keys(held))
    assert detail(s, id)["allowed_actions"] == ~w(open history fork update forget)
    again = fn r, rev -> Map.merge(resume, %{"request_id" => r, "expected_rev" => rev}) end
    refused = again.("again", detail(s, id)["revision"])
    assert {:error, :held_elsewhere} = Service.call(s, refused)
    assert length(read_requests(ctx.project, "sent")) == 1

    {:ok, rows} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(rows, &(&1.vendor == "codex"))
    free = {:catalog, {:holders, source, %{}, System.os_time(:second) + 60}}
    assert {:ok, [_]} = MachineStore.operation(free, server: ctx.store)

    s = %{s | opts: Keyword.put(s.opts, :prepare, &renewing_driver/3)}
    assert {:ok, _} = Service.call(s, again.("accepted", detail(s, id)["revision"]))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert %{"holder" => "idle", "activity" => "idle"} = opened = detail(s, id)
    refute Map.has_key?(opened, "status")
  end

  test "a turn waiting for the owner reads needs an answer on its row and page", ctx do
    {_, %{"task_id" => id}} = launch(ctx.phone)

    assert {:ok, %{"rows" => [%{"activity" => "needs_answer"}]}} =
             Service.call(ctx.phone, request(ctx.phone, "list"))

    assert %{"activity" => "needs_answer", "needs_input" => true} = view = detail(ctx.phone, id)
    refute "fork" in view["allowed_actions"]
    # Its choices wait for the turn, which is what the refusal says.
    fields = Map.take(view, ~w(task_id agent folder_id))
    choices = request(ctx.phone, "options", fields)
    assert {:error, :turn_active} = Service.call(ctx.phone, choices)

    # Nothing of its folder's commands rests on the turn, so the next message can be written.
    listed =
      Commands.kept("codex", [%{name: "orchard", kind: "skill", sign: "$", path: "/shelf"}])

    facts = fn _task, _opts -> {:ok, %{models: [], commands: listed}} end
    s = %{ctx.phone | opts: Keyword.put(ctx.phone.opts, :inspect_agent, facts)}
    assert %{"commands" => [shown]} = send!(s, request(s, "commands", fields))
    assert %{"name" => "orchard", "kind" => "skill"} = shown
    refute is_map_key(shown, "path")
  end

  # Codex opens the first session with thread/start and a fork with
  # thread/fork, takes the name each new session sends beside its first
  # turn, then runs that turn, which completes. The fork's next turns resume it.
  defp forking_driver(task, _, _) do
    script = ~S"""
    set -eu
    IFS= read -r setup
    echo '{"id":1,"result":{"userAgent":"fermix/0.178.0"}}'
    IFS= read -r initialized
    IFS= read -r start
    printf '%s\n' "$start" >> sessions
    case "$start" in
      *thread/fork*|*forked-native*) thread=forked-native ;;
      *) thread=first-native ;;
    esac
    printf '{"id":2,"result":{"thread":{"id":"%s","forkedFromId":"first-native"},"cwd":"%s","approvalPolicy":"on-request","approvalsReviewer":"user","sandbox":{"type":"readOnly"},"model":"gpt","modelProvider":"openai"}}\n' "$thread" "$PWD"
    IFS= read -r turn
    printf '%s\n' "$turn" >> sent
    named=
    case "$start" in
      *thread/resume*) ;;
      *) IFS= read -r name; printf '%s\n' "$name" >> names; named='{"id":4,"result":{}}' ;;
    esac
    printf '{"id":3,"result":{"turn":{"id":"turn-%s-%s"}}}\n' "$thread" "$$"
    if [ -n "$named" ]; then echo "$named"; fi
    printf '{"method":"turn/completed","params":{"threadId":"%s","turn":{"id":"turn-%s-%s","status":"completed"}}}\n' "$thread" "$thread" "$$"
    """

    {:ok,
     %{
       program: "/bin/sh",
       launch: CodingDriver.stays_up(),
       driver: "codex",
       extra_folders: [],
       argv: ["-c", script],
       cwd: task.cwd,
       env: %{}
     }}
  end

  test "a fork starts a new session from the original's history and leaves the original as it was",
       ctx do
    parent = self()

    prepare = fn task, req, opts ->
      send(parent, {:prepared, task})
      forking_driver(task, req, opts)
    end

    s = %{ctx.phone | opts: Keyword.put(ctx.opts, :prepare, prepare)}
    {start, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    assert {:ok, %{"task_id" => id}} = Service.call(s, start)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    ended(ctx, s, id)
    source = detail(s, id)
    assert "fork" in source["allowed_actions"]

    fields = %{
      "intent" => "fork",
      "task_id" => id,
      "expected_rev" => source["revision"],
      "text" => "Try it the other way"
    }

    stale = request(s, "turn", %{fields | "expected_rev" => source["revision"] + 1})
    assert {:error, {:stale_revision, _}} = Service.call(s, stale)

    assert {:ok, %{"task_id" => fork, "revision" => 1}} =
             Service.call(s, request(s, "turn", fields))

    refute fork == id
    assert_receive {:prepared, %{task_id: ^fork, native_id: nil, fork_of: "first-native"}}
    assert_receive {:coding_activity, _, ^fork, :completed}, 15_000
    ended(ctx, s, fork)

    assert [_, %{"method" => "thread/fork", "params" => %{"threadId" => "first-native"}}] =
             read_requests(ctx.project, "sessions")

    assert %{"revision" => rev, "title" => title} = detail(s, id)
    assert rev == source["revision"] and title == source["title"]

    assert %{"agent" => "codex", "title" => ^title, "folder_id" => folder} =
             forked = detail(s, fork)

    assert folder == source["folder_id"]
    assert %{"purpose" => "fork", "source_task" => ^id} = forked

    assert [
             %{"method" => "thread/name/set", "params" => first},
             %{"method" => "thread/name/set", "params" => copy}
           ] = read_requests(ctx.project, "names")

    assert first == %{"threadId" => "first-native", "name" => "one confidential instruction"}
    assert copy == %{"threadId" => "forked-native", "name" => title}
  end

  # The owner forks a session at work in a terminal to go on beside it, and goes
  # on there for as long as the terminal works.
  test "a session a terminal works in can be forked, and its fork takes every turn", ctx do
    s = %{ctx.phone | opts: Keyword.put(ctx.opts, :prepare, &forking_driver/3)}
    {start, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    id = finished(ctx, s, start)
    {:ok, rows} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(rows, &(&1.vendor == "codex"))
    live = %{"first-native" => :working}
    held = {:catalog, {:holders, source, live, System.os_time(:second) + 60}}
    assert {:ok, [_]} = MachineStore.operation(held, server: ctx.store)

    turn = fn intent, task ->
      fields = %{"intent" => intent, "task_id" => task, "text" => "Try it the other way"}
      request(s, "turn", Map.put(fields, "expected_rev", detail(s, task)["revision"]))
    end

    assert {:error, :external_writer} = Service.call(s, turn.("continue", id))
    fork = finished(ctx, s, turn.("fork", id))
    assert %{"purpose" => "fork", "source_task" => ^id} = detail(s, fork)
    assert ^fork = finished(ctx, s, turn.("continue", fork))
    assert %{"activity" => "open_elsewhere"} = detail(s, id)
  end

  defp finished(ctx, s, request) do
    assert {:ok, %{"task_id" => id}} = Service.call(s, request)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    ended(ctx, s, id)
    id
  end

  test "a fork of a build names the build as its source, never the build's spec", ctx do
    {_design, attrs, _} = spec(ctx)
    s = %{ctx.phone | opts: Keyword.put(ctx.opts, :prepare, &forking_driver/3)}
    build = %{attrs | "agent" => "codex"}
    assert {:ok, %{"task_id" => id}} = Service.call(s, request(s, "turn", build))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    ended(ctx, s, id)
    source = detail(s, id)
    assert %{"purpose" => "build", "spec_id" => spec, "title" => "Build · proposal.md"} = source
    assert is_binary(spec)

    fields = %{
      "intent" => "fork",
      "task_id" => id,
      "expected_rev" => source["revision"],
      "text" => "Try it the other way"
    }

    assert {:ok, %{"task_id" => fork}} = Service.call(s, request(s, "turn", fields))
    assert_receive {:coding_activity, _, ^fork, :completed}, 15_000
    ended(ctx, s, fork)
    assert %{"purpose" => "fork", "source_task" => ^id, "spec_id" => nil} = detail(s, fork)

    named =
      for %{"params" => %{"name" => name, "threadId" => thread}} <-
            read_requests(ctx.project, "names"),
          do: {thread, name}

    assert named == [
             {"first-native", "Build · proposal.md"},
             {"forked-native", "Build · proposal.md"}
           ]
  end

  test "the agent's own writes just after a Fermix turn ends are not another app's", ctx do
    s = %{ctx.phone | opts: Keyword.put(ctx.opts, :prepare, &forking_driver/3)}
    {start, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    assert {:ok, %{"task_id" => id}} = Service.call(s, start)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    ended(ctx, s, id)

    assert {:ok, %{"turns" => [%{"ended_at" => at}]}} =
             Service.call(s, request(s, "details", %{"task_id" => id}))

    {:ok, sources} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(sources, &(&1.vendor == "codex"))
    {:ok, folder} = Folders.folder(ctx.project, source, ctx.opts)

    write = fn time ->
      fields = %{native_id: "first-native", agent: "codex", source: "cli", updated_at: time}
      delta = {:catalog, {:delta, source, [Map.merge(folder, fields)]}}
      assert {:ok, moved} = MachineStore.operation(delta, server: ctx.store)
      {moved, detail(s, id)["activity"]}
    end

    assert write.(at + 2) == {0, "idle"}
    # Its process may close a moment after its turn ended.
    assert write.(at + 3600) == {1, "open_elsewhere"}
  end

  # A start whose scripted Codex answers the opening with `opened`, then, once
  # it has the prompt, says `then`. Whatever it reads after that is kept.
  defp refused_start(ctx, opened, then) do
    script =
      ~S"""
      set -eu
      IFS= read -r setup
      echo '{"id":1,"result":{"userAgent":"fermix/0.177.4"}}'
      IFS= read -r initialized
      IFS= read -r start
      printf 'OPENED\n' "$PWD"
      if IFS= read -r turn; then printf '%s\n' "$turn" >> sent; fi
      THEN
      if IFS= read -r input; then printf '%s\n' "$input" >> after; fi
      """
      |> String.replace("OPENED", opened)
      |> String.replace("THEN", then)

    prepare = fn task, _, _ ->
      {:ok,
       %{
         program: "/bin/sh",
         launch: CodingDriver.stays_up(),
         driver: "codex",
         extra_folders: [],
         argv: ["-c", script],
         cwd: task.cwd,
         env: %{}
       }}
    end

    s = %{ctx.phone | opts: Keyword.put(ctx.opts, :prepare, prepare)}
    {start, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    assert {:ok, %{"task_id" => id}} = Service.call(s, start)
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000
    ended(ctx, s, id)
    {s, id}
  end

  defp failed_turn(s, id) do
    assert {:ok, %{"turns" => [turn]}} =
             Service.call(s, request(s, "details", %{"task_id" => id}))

    Map.take(turn, ["failure", "failure_message"])
  end

  @opened ~S({"id":2,"result":{"thread":{"id":"native-r"},"cwd":"%s","approvalPolicy":"on-request","approvalsReviewer":"user","sandbox":{"type":"readOnly"},"model":"gpt","modelProvider":"openai"}})

  test "a thread Codex opens in another folder ends the turn as a different session", ctx do
    elsewhere = String.replace(@opened, ~S("cwd":"%s"), ~S("cwd":"%s/elsewhere"))
    {s, id} = refused_start(ctx, elsewhere, "")
    assert %{"failure" => "binding_mismatch", "failure_message" => sentence} = failed_turn(s, id)

    assert sentence ==
             "The CLI opened a different session. Check the original session before resuming."

    refute File.exists?(Path.join(ctx.project, "sent"))
  end

  test "a turn Codex starts beside the one Fermix asked for ends the turn as unexpected", ctx do
    beside =
      ~S(printf '%s\n' '{"id":3,"result":{"turn":{"id":"first"}}}' '{"method":"turn/started","params":{"threadId":"native-r","turn":{"id":"second"}}}')

    {s, id} = refused_start(ctx, @opened, beside)
    assert %{"failure" => "unexpected_turn", "failure_message" => sentence} = failed_turn(s, id)
    assert sentence == Protocol.failure_message("unexpected_turn")
    assert sentence =~ "did something Fermix did not expect"
    assert [%{"method" => "turn/start"}] = read_requests(ctx.project, "sent")
  end

  test "a provider policy refusal fails exactly once without opening an account incident", ctx do
    prepare = fn task, req, opts ->
      {:ok, %{argv: ["-c", script]} = plan} = renewing_driver(task, req, opts)

      denied =
        String.replace(
          script,
          ~s("unauthorized"),
          ~s({"httpConnectionFailed":{"httpStatusCode":403}})
        )

      {:ok, %{plan | argv: ["-c", denied]}}
    end

    s = %{ctx.phone | opts: Keyword.put(ctx.opts, :prepare, prepare)}
    {draft, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    assert {:ok, %{"task_id" => id}} = Service.call(s, draft)
    failed_once_running!(id)
    assert %{"failure" => "forbidden"} = detail(s, id)
    assert {:ok, %{"entries" => [%{"status" => "failed"}]}} = Service.call(s, request(s, "inbox"))

    assert {:ok, %{"turns" => [%{"failure" => "forbidden", "failure_message" => safe}]}} =
             Service.call(s, request(s, "details", %{"task_id" => id}))

    refute safe =~ "private details"
  end

  # OpenAI can end a sign-in with its file unchanged: the turn is what
  # finds out, so the next read asks Codex again.
  test "a Codex turn that ends signed out ends the kept answer about its account", ctx do
    test = self()

    check = fn v, _ ->
      send(test, {:asked, v})
      %{vendor: v, account_id: "userA", ready: true, state: :ready}
    end

    keeping = [
      account_check: start_supervised!({AccountCheck, name: nil}),
      check: check,
      profile_mark: fn _ -> {{1}, {1}, :file} end,
      prepare: &renewing_driver/3
    ]

    s = %{ctx.phone | opts: Keyword.merge(ctx.opts, keeping)}
    {draft, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    assert {:ok, %{"task_id" => id}} = Service.call(s, draft)
    failed_once_running!(id)
    assert_received {:asked, "codex"}
    assert {:ok, _, _} = Options.account(s, %{agent: "codex"})
    assert_received {:asked, "codex"}
    assert {:ok, _, _} = Options.account(s, %{agent: "codex"})
    refute_received {:asked, _}
  end

  # A menu read before the vendor took a model away still offers it, and no
  # file shows the change: the turn is what finds out, in the vendor's words.
  test "a turn refused for its model or its permissions has the CLI's choices read again", ctx do
    gone = {"unauthorized", "modelNotFound"}

    for {said, plan, failure, asked_again?} <- [
          {gone, %{}, "model_unavailable", true},
          {{"", ""}, %{model: "other"}, "incompatible", true},
          {{"unauthorized", "usageLimitExceeded"}, %{}, "quota", false}
        ] do
      s = refusing(ctx, said, plan)
      {draft, grant} = draft(s)
      assert {:ok, _} = Service.call(s, grant)
      req = %{"agent" => "codex", "folder_id" => draft["folder_id"]}
      assert {:ok, view} = Options.describe(s, req)
      assert_received {:probed, "codex"}
      assert {:ok, %{"task_id" => id}} = Service.call(s, draft)
      assert_receive {:coding_activity, _, ^id, :failed}, 15_000
      assert %{"failure" => ^failure} = detail = detail(s, id)
      if said == gone, do: assert(detail["vendor_message"] == "private details")

      assert {:ok, ^view} = Options.describe(s, req)
      if asked_again?, do: assert_received({:probed, "codex"})
      refute_received {:probed, _}
    end
  end

  # A scope whose Codex answers a probe and then fails its turn: its error
  # reads `with` in place of `word`, and its launch asked for `plan` too.
  defp refusing(ctx, {word, with}, plan) do
    test = self()
    failing = System.unique_integer([:positive])

    inspect_agent = fn %{agent: agent}, _opts ->
      send(test, {:probed, agent})
      model = %{model: "gpt", label: "Model A", efforts: [], default: true, overflow: false}
      facts = %{version: "0.177.4", binary: "/bin/cat", config: %{}, default_model: "gpt"}
      {:ok, Map.put(facts, :models, [model])}
    end

    prepare = fn task, req, opts ->
      {:ok, %{argv: ["-c", script]} = built} = renewing_driver(task, req, opts)
      script = String.replace(script, "same-native", "native-#{failing}")
      {:ok, Map.merge(%{built | argv: ["-c", String.replace(script, word, with)]}, plan)}
    end

    facts = start_supervised!(Supervisor.child_spec({AgentFacts, name: nil}, id: make_ref()))
    # Nothing of the machine the test runs on is part of what the CLI read.
    vendor = for key <- ~w(codex_home system_root)a, do: {key, ctx.project}
    more = [agent_facts: facts, inspect_agent: inspect_agent, prepare: prepare]
    more = Keyword.put(more, :vendor_opts, vendor)
    %{ctx.phone | opts: Keyword.merge(ctx.opts, more)}
  end

  @tag :own_worker
  test "after a native sign-out the same owner resumes the same thread only on an explicit next Send",
       ctx do
    s = %{ctx.phone | opts: Keyword.put(ctx.opts, :prepare, &renewing_driver/3)}
    manager = s.opts[:worker]
    {draft, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    assert {:ok, %{"task_id" => id, "thread_id" => thread} = original} = Service.call(s, draft)
    failed_once_running!(id)

    assert %{"last_result" => "failed", "failure" => "signed_out", "failure_message" => message} =
             detail(s, id)

    refute message =~ "private"
    assert detail(s, id)["vendor_message"] == "private details"
    # The sign-in comes first, and the result it holds back is still counted.
    assert {:ok, %{"entries" => [%{"kind" => "login", "unread" => 1}], "waiting" => 1}} =
             Service.call(s, request(s, "inbox"))

    check = request(s, "check", %{"agent" => "codex"})
    assert {:ok, %{"ready" => true} = agent} = Service.call(s, check)
    refute Map.has_key?(agent, "account_id")
    assert {:ok, %{"entries" => [%{"status" => "failed"}]}} = Service.call(s, request(s, "inbox"))
    assert {:ok, ^original} = Service.call(s, draft)
    sent = Path.join(ctx.project, "sent")
    assert length(File.read!(sent) |> String.split("\n", trim: true)) == 1

    assert %{"last_result" => "failed", "revision" => rev} = detail(s, id)

    resume =
      request(s, "turn", %{
        "intent" => "continue",
        "text" => "Continue after sign-in",
        "task_id" => id,
        "expected_rev" => rev
      })

    assert {:ok, %{"task_id" => ^id, "thread_id" => ^thread, "turn_id" => next}} =
             Service.call(s, resume)

    assert next != original["turn_id"]
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert Process.alive?(manager) and WorkerManager.status(manager).active == 0

    assert {:ok, %{"turns" => [b, a]}} =
             Service.call(s, request(s, "details", %{"task_id" => id}))

    assert a["status"] == "failed" and a["failure"] == "signed_out" and is_binary(a["turn_ref"])
    assert b["previous_ref"] == a["turn_ref"] and b["status"] == "completed"

    assert [
             %{"method" => "thread/start"},
             %{"method" => "thread/resume", "params" => %{"threadId" => "same-native"}}
           ] =
             read_requests(ctx.project, "sessions")

    assert length(read_requests(ctx.project, "sent")) == 2
  end

  # The owner's media store as Code sees it: each named file is copied into
  # the computer's copies folder `dir` for one turn, as
  # `MediaStore.materialize_attachment/2` does.
  defp attaching(ctx, held) do
    dir = Attachments.copies_dir(ctx.opts)
    File.mkdir_p!(dir)

    copy = fn id ->
      case Map.fetch(held, id) do
        {:ok, {name, bytes}} ->
          path = Path.join(dir, "#{id}-#{System.unique_integer([:positive])}.bin")
          File.write!(path, bytes)
          {:ok, %{attach_id: id, file_name: name, path: path}}

        :error ->
          {:error, :unknown_attachment}
      end
    end

    {dir, [attachments: %{max_bytes: 20_971_520, copy: copy}]}
  end

  defp picture(w, h),
    do:
      <<0x89, "PNG\r\n", 0x1A, "\n", 13::32, "IHDR", w::32, h::32, 8, 6, 0, 0, 0, 0::32, 0::32,
        "IEND", 0::32>>

  # The turn's process has exited and the store has settled its end.
  defp ended(ctx, s, id) do
    case Registry.lookup(ctx.opts[:active], {s.home, s.executor_id, s.owner, id}) do
      [{pid, _}] ->
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 15_000

      [] ->
        :ok
    end

    seen_by_store(ctx.store, id)
  end

  # The store hears of an owner's end by a message of its own, which can come
  # after the test's, and only then removes the turn's copies. The owners it
  # still watches are read once every message is reported, so none is missed.
  defp seen_by_store(store, id) do
    :ok = :sys.install(store, {&heard/3, self()})
    watched = store |> :sys.get_state() |> Map.get(:observers, %{})

    for {ref, {_scope, %{task_id: ^id}}} <- watched,
        do: assert_receive({:store_heard, ^ref}, 15_000)

    assert {:ok, _} = MachineStore.operation(:restart_snapshot, server: store)
  end

  defp heard(test, {:in, {:DOWN, ref, :process, _, _}}, _state),
    do: tap(test, &send(&1, {:store_heard, ref}))

  defp heard(test, _event, _state), do: test

  test "only this computer's hello offers files, and only while a store is supplied", ctx do
    who = %{device: "mac", client: :desktop, role: :primary, owner: "main", caller: :independent}
    assert {:ok, _, %{targets: [target]}} = Service.open(who, ctx.opts)
    refute Map.has_key?(target, :attachments)

    {_, files} = attaching(ctx, %{})
    assert {:ok, _, %{targets: [target]}} = Service.open(who, ctx.opts ++ files)
    assert target.attachments == %{max_files: 8, max_bytes: 20_971_520}
  end

  test "Codex gets pictures as copies by path and other files named after the text, until the turn ends",
       ctx do
    held = %{"shot_01" => {"shot.png", picture(40, 30)}, "notes_02" => {"notes.txt", "remember"}}
    {dir, files} = attaching(ctx, held)
    s = %{ctx.phone | opts: Keyword.merge(ctx.opts, files ++ [prepare: &arguments_driver/3])}
    {start, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    req = Map.put(start, "attach_ids", ["shot_01", "notes_02"])
    assert {:ok, %{"task_id" => id} = receipt} = Service.call(s, req)
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000

    assert [%{"method" => "turn/start", "params" => %{"input" => input}}] =
             read_requests(ctx.project, "sent")

    assert [%{"type" => "localImage", "path" => shot}, %{"type" => "text", "text" => text}] =
             input

    # Each copy keeps its owner's name in a folder of the turn's own. The
    # turn has ended and may already have removed them: the paths come from
    # what the agent was sent, never from the folder.
    turn = Path.dirname(shot)
    assert Path.dirname(turn) == dir and Path.basename(shot) == "shot.png"

    assert text ==
             "one confidential instruction\n\nAttached files:\n- notes.txt: #{turn}/notes.txt"

    # Codex reads the copy in its sandbox, as any file: its launch is as it was.
    assert launched(ctx) == []

    ended(ctx, s, id)
    assert File.ls!(dir) == []

    # The attach ids are part of the request: a retry returns its receipt,
    # other files under the same request ID are a conflict.
    assert {:ok, ^receipt} = Service.call(s, req)
    assert {:error, :request_conflict} = Service.call(s, %{req | "attach_ids" => ["shot_01"]})
    assert length(read_requests(ctx.project, "sent")) == 1
  end

  test "Claude gets each picture's bytes from the worker, beside its text", ctx do
    bytes = picture(64, 48)
    {dir, files} = attaching(ctx, %{"shot_01" => {"shot.png", bytes}})
    {s, id} = claude_resume(ctx, "sole", files, %{"attach_ids" => ["shot_01"]})
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000

    assert [
             %{
               "message" => %{
                 "content" => [image, %{"type" => "text", "text" => "Private follow-up"}]
               }
             }
           ] =
             read_requests(ctx.project, "sent")

    assert image == %{
             "type" => "image",
             "source" => %{
               "type" => "base64",
               "media_type" => "image/png",
               "data" => Base.encode64(bytes)
             }
           }

    ended(ctx, s, id)
    assert File.ls!(dir) == []
  end

  # Claude Code reads a file outside the session's folders only on a rule
  # or after asking: the turn launches with one rule for each file its
  # message names, by that file's own path, and none for a picture, which
  # it is sent whole.
  test "Claude reads the files its message names without asking, and nothing more", ctx do
    held = %{"shot_01" => {"shot.png", picture(64, 48)}, "notes_02" => {"notes.txt", "remember"}}
    {dir, files} = attaching(ctx, held)
    script = claude_script(~S(printf '%s\n' "$@" > launched))
    named = %{"attach_ids" => ["shot_01", "notes_02"]}
    {s, id} = claude_resume(ctx, "sole", files, named, script)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000

    assert [%{"message" => %{"content" => [%{"type" => "image"}, %{"text" => text}]}}] =
             read_requests(ctx.project, "sent")

    assert "Private follow-up\n\nAttached files:\n- notes.txt: " <> notes = text
    assert Path.dirname(Path.dirname(notes)) == dir and Path.basename(notes) == "notes.txt"

    assert launched(ctx) == ["--resume", @claude_id, "--allowedTools", "Read(/" <> notes <> ")"]

    ended(ctx, s, id)
    assert File.ls!(dir) == []
  end

  # A kept session's CLI was started without the rule a new file needs.
  test "a Send with a file Claude must read unloads its kept session and loads it with the rule",
       ctx do
    {dir, files} = attaching(ctx, %{"notes_02" => {"notes.txt", "remember"}})
    script = claude_script(~S(printf '%s\n' "$@" > launched)) <> @at_rest
    {s, id} = claude_resume(ctx, "sole", files, %{}, script)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert [{pid, _}] = Registry.lookup(ctx.opts[:active], {s.home, s.executor_id, s.owner, id})
    assert %{rest: {:idle, _}} = :sys.get_state(pid)
    assert launched(ctx) == ["--resume", @claude_id]
    ref = Process.monitor(pid)

    follow_up =
      request(s, "turn", %{
        "intent" => "continue",
        "task_id" => id,
        "text" => "And these notes",
        "expected_rev" => detail(s, id)["revision"],
        "attach_ids" => ["notes_02"]
      })

    assert {:ok, %{"task_id" => ^id}} = Service.call(s, follow_up)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000

    assert [_, %{"message" => %{"content" => [%{"text" => text}]}}] =
             read_requests(ctx.project, "sent")

    assert "And these notes\n\nAttached files:\n- notes.txt: " <> notes = text
    assert Path.dirname(Path.dirname(notes)) == dir
    assert launched(ctx) == ["--resume", @claude_id, "--allowedTools", "Read(/" <> notes <> ")"]
  end

  # Every argument the scripted CLI's latest launch was started with.
  defp launched(ctx),
    do: ctx.project |> Path.join("launched") |> File.read!() |> String.split("\n", trim: true)

  # The settings it was started with.
  defp stated(ctx) do
    [_flag, json | _] = ctx |> launched() |> Enum.drop_while(&(&1 != "--settings"))
    Jason.decode!(json)
  end

  @tag :own_worker
  test "a file the turn cannot take starts nothing, keeps no copy and says which and why", ctx do
    held = %{
      "shot_01" => {"shot.png", picture(40, 30)},
      "spin_02" => {"spin.gif", FermixTestSupport.AttachmentFixtures.animated_gif()}
    }

    {dir, files} = attaching(ctx, held)
    s = %{ctx.phone | opts: Keyword.merge(ctx.opts, files)}
    {start, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    named = &Map.merge(start, %{"attach_ids" => &1, "request_id" => &2})

    assert {:error, :attachment_missing} = Service.call(s, named.(~w(shot_01 gone_03), "gone"))

    assert {:error, {:attachment_invalid, animation}} =
             Service.call(s, named.(~w(shot_01 spin_02), "animated"))

    assert animation ==
             "Codex cannot take the animation “spin.gif”. Attach a still picture instead."

    assert {:error, {:attachment_invalid, _}} =
             Service.call(s, named.(~w(shot_01 shot_01), "twice"))

    assert {:error, :attachments_unsupported} =
             Service.call(ctx.phone, named.(["shot_01"], "no_store"))

    assert File.ls!(dir) == []
    assert %{status: :stopped} = WorkerManager.status(ctx.opts[:worker])
    refute File.exists?(Path.join(ctx.project, "starts"))
    assert {:ok, %{"rows" => []}} = Service.call(s, request(s, "list"))
  end

  test "a steering message takes no files", ctx do
    {dir, files} = attaching(ctx, %{"shot_01" => {"shot.png", picture(4, 4)}})
    s = %{ctx.phone | opts: Keyword.merge(ctx.opts, files)}

    steer =
      request(s, "steer", %{
        "task_id" => "task_01",
        "turn_id" => "turn_01",
        "text" => "Also this",
        "expected_rev" => 1,
        "attach_ids" => ["shot_01"]
      })

    assert {:error, :unknown_field} = Service.call(s, steer)
    assert File.ls!(dir) == []
  end

  defp read_requests(root, name) do
    Path.join(root, name)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  test "a durable rule requires a separate actor-bound preview before any native answer", ctx do
    prepare = fn task, _, _ ->
      script = ~S"""
      set -eu
      IFS= read -r init
      echo '{"type":"bound","native_id":"native"}'
      IFS= read -r send
      echo '{"type":"decision","ref":"original","kind":"command","title":"Run tests","detail":"make test","choices":[{"id":"exact","kind":"save_rule","label":"Save","rule":{"match":"make test","destination":"codex_rules","impact":"Future calls","revoke":"Edit rules"}}]}'
      IFS= read -r answer
      printf '%s\n' "$answer" > answer
      echo '{"type":"resolved","ref":"original"}'
      echo '{"type":"result","outcome":"completed"}'
      """

      {:ok,
       %{
         program: "/bin/sh",
         launch: CodingDriver.stays_up(),
         argv: ["-c", script],
         env: %{},
         cwd: task.cwd
       }}
    end

    s = %{ctx.phone | opts: Keyword.put(ctx.opts, :prepare, prepare)}
    {_, r} = launch(s)
    assert %{"pending" => [card], "revision" => rev} = detail(s, r["task_id"])
    assert [%{"requires_confirmation" => true, "id" => id}] = card["choices"]

    input = %{
      "expected_rev" => rev,
      "task_id" => r["task_id"],
      "turn_id" => r["turn_id"],
      "decision_id" => card["decision_id"],
      "digest" => card["digest"],
      "choice_id" => id
    }

    assert {:error, :confirmation_required} = Service.call(s, request(s, "answer", input))
    preview = request(s, "rule_preview", input)

    assert {:ok,
            %{
              "confirmation_id" => token,
              "rule" => %{"match" => "make test", "destination" => "codex_rules"}
            }} = Service.call(s, preview)

    assert {:ok, %{"confirmation_id" => ^token}} = Service.call(s, preview)
    data = Map.put(input, "confirmation_id", token)

    assert {:error, :confirmation_required} =
             Service.call(ctx.desktop, request(ctx.desktop, "answer", data))

    refute File.exists?(Path.join(ctx.project, "answer"))
    req = request(s, "answer", data)
    assert {:ok, %{"accepted" => true}} = Service.call(s, req)
    assert_receive {:coding_activity, _, _, :completed}, 15_000
    assert {:ok, %{"accepted" => true}} = Service.call(s, req)

    assert %{"choice" => "exact", "ref" => "original"} =
             ctx.project |> Path.join("answer") |> File.read!() |> Jason.decode!()

    assert {:error, :already_terminal} = Service.call(s, preview)
  end

  test "an approved one-shot change does not ask again when the next launch comes from chat",
       ctx do
    {draft, grant} = draft(ctx.phone)
    assert {:ok, _} = Service.call(ctx.phone, grant)
    opts = [server: ctx.phone.repo, epoch: 1]

    attrs = %{
      vendor: "codex",
      rail: "local",
      status: "starting",
      cwd: ctx.project,
      worktree_root: ctx.project,
      lock_roots: [ctx.project],
      artifacts_dir: ctx.project,
      origin_kind: "chat",
      origin_session_id: "main",
      delivery_mode: "reply"
    }

    {:ok, run} = Ledger.admit(attrs, opts)
    file = ".mcp.json"
    File.write!(Path.join(ctx.project, file), ~s({"mcpServers":{}}))
    delta = %{"before" => nil, "after" => "changed", "commit_clears" => false}
    changes = %{ctx.project => %{file => delta}}

    assert {:ok, _} =
             Ledger.terminalize(run.id, "completed", %{vendor_config_changes: changes}, opts)

    assert {:ok, [_]} = Ledger.unresolved_vendor_config(opts)
    folder = draft["folder_id"]
    read = request(ctx.phone, "configuration", %{"folder_id" => folder})

    assert {:ok, %{"digest" => digest, "revision" => rev, "pending" => true}} =
             Service.call(ctx.phone, read)

    decision = %{"folder_id" => folder, "expected_rev" => rev, "digest" => digest}
    assert {:ok, _} = Service.call(ctx.phone, request(ctx.phone, "acknowledge", decision))
    assert {:ok, []} = Ledger.unresolved_vendor_config(opts)
  end

  test "a startup configuration change blocks every new provider until its exact digest is approved",
       ctx do
    {first, r} = launch(ctx.phone)
    folder = first["folder_id"]
    config = Path.join(ctx.project, ".mcp.json")
    File.write!(config, ~s({"mcpServers":{},"private":"not for the wire"}))

    stop =
      request(ctx.desktop, "cancel", %{
        "turn_id" => r["turn_id"],
        "task_id" => r["task_id"],
        "expected_rev" => detail(ctx.desktop, r["task_id"])["revision"]
      })

    assert {:ok, _} = Service.call(ctx.desktop, stop)
    assert_receive {:coding_activity, _, _, :interrupted}, 15_000

    # Reading the history launches nothing, so a pending review leaves it open.
    assert %{
             "configuration_pending" => true,
             "restriction" => "vendor_config_changed",
             "allowed_actions" => ~w(open history configuration)
           } = detail(ctx.phone, r["task_id"])

    assert {:ok, %{"rows" => [%{"configuration_pending" => true}]}} =
             Service.call(ctx.phone, request(ctx.phone, "list"))

    blocked = %{first | "request_id" => "after_edit", "agent" => "claude"}
    assert {:error, :vendor_config_changed} = Service.call(ctx.phone, blocked)
    assert File.read!(Path.join(ctx.project, "starts")) == "opened\n"

    peek = request(ctx.phone, "configuration", %{"folder_id" => folder})

    assert {:ok,
            %{"pending" => true, "revision" => rev, "digest" => digest, "changes" => changes} =
              proof} =
             Service.call(ctx.phone, peek)

    assert [%{"name" => ".mcp.json", "change" => "created"}] = changes
    refute inspect(proof) =~ ctx.project
    refute inspect(proof) =~ "not for the wire"
    params = %{"folder_id" => folder, "expected_rev" => rev, "digest" => digest}

    assert {:error, :stale_config} =
             Service.call(ctx.desktop, request(ctx.desktop, "acknowledge", params))

    File.write!(config, String.duplicate("x", 300_000))
    assert {:error, :config_too_large} = Service.call(ctx.phone, peek)

    assert {:error, :config_too_large} =
             Service.call(ctx.phone, request(ctx.phone, "acknowledge", params))

    File.write!(config, ~s({"mcpServers":{}}))

    assert {:error, :stale_config} =
             Service.call(ctx.phone, request(ctx.phone, "acknowledge", params))

    assert {:ok, %{"digest" => current}} = Service.call(ctx.phone, peek)
    refute current == digest
    ack = request(ctx.phone, "acknowledge", %{params | "digest" => current})
    assert {:ok, %{"accepted" => true}} = Service.call(ctx.phone, ack)
    assert {:ok, %{"accepted" => true}} = Service.call(ctx.phone, ack)
    assert %{"configuration_pending" => false} = detail(ctx.phone, r["task_id"])
    assert {:ok, %{"pending" => false}} = Service.call(ctx.phone, peek)

    assert {:ok, %{"task_id" => next}} =
             Service.call(ctx.phone, %{blocked | "request_id" => "new_action"})

    assert_receive {:coding_activity, _, ^next, :needs_input}, 15_000
    assert File.read!(Path.join(ctx.project, "starts")) == "opened\nopened\n"
  end

  # Nothing is left to ask the owner about a file that is back as it was, so the
  # look that finds it so frees the folder, and each app takes its rows again.
  test "a startup file put back as it was frees its folder, and every app hears", ctx do
    {first, r} = launch(ctx.phone)
    config = Path.join(ctx.project, ".mcp.json")
    File.write!(config, ~s({"mcpServers":{}}))

    stop =
      request(ctx.desktop, "cancel", %{
        "turn_id" => r["turn_id"],
        "task_id" => r["task_id"],
        "expected_rev" => detail(ctx.desktop, r["task_id"])["revision"]
      })

    assert {:ok, _} = Service.call(ctx.desktop, stop)
    assert_receive {:coding_activity, _, _, :interrupted}, 15_000
    assert %{"restriction" => "vendor_config_changed"} = detail(ctx.phone, r["task_id"])

    look = fn ->
      Service.call(
        ctx.phone,
        request(ctx.phone, "configuration", %{"folder_id" => first["folder_id"]})
      )
    end

    assert {:ok, %{"pending" => true}} = look.()
    SafeRm.rm!(config)
    index_heard()
    assert {:ok, %{"pending" => false, "changes" => []}} = look.()
    id = ctx.phone.executor_id
    assert_received {:coding_index, ^id}
    assert %{"configuration_pending" => false} = detail(ctx.phone, r["task_id"])
  end

  # The turn itself is news to its owner's apps alone. What it left of the files is news to all.
  test "a turn's end that leaves a change is told once to each list with a session there", ctx do
    config = Path.join(ctx.project, ".mcp.json")
    assert told_by_end(ctx, fn -> File.write!(config, ~s({"mcpServers":{}})) end) == [1, 1, 1]
  end

  test "a turn's end that leaves the files as they were is told to no list", ctx do
    assert told_by_end(ctx, fn -> :ok end) == [0, 0, 0]
  end

  # How often the end of a turn at work, after `changes`, has the lists of its owner, of another
  # owner in that home and of another home read again. Those two have a session there as well.
  defp told_by_end(ctx, changes) do
    {:ok, [dir]} = Workspace.physical_roots([ctx.project])
    %{home: home, owner: owner, executor_id: executor} = ctx.phone
    registry = ctx.opts[:registry]
    others = [{home, "guest"}, {"elsewhere", owner}]
    others = for whose <- others, do: ListApp.start!(registry, whose, ctx.store, dir)
    apps = [ListApp.start!(registry, {home, owner}) | others]

    {_, r} = launch(ctx.phone)
    assert [{pid, _}] = Registry.lookup(ctx.opts[:active], {home, executor, owner, r["task_id"]})
    ref = WatchedProcess.monitor!(pid)
    :ok = changes.()
    rev = detail(ctx.phone, r["task_id"])["revision"]
    for app <- apps, do: ListApp.told(app)
    stop = r |> Map.take(~w(turn_id task_id)) |> Map.put("expected_rev", rev)
    assert {:ok, _} = Service.call(ctx.phone, request(ctx.phone, "cancel", stop))
    assert_receive {:DOWN, ^ref, :process, _, _}, 15_000
    for app <- apps, do: Enum.count(ListApp.told(app), &(&1 == {:coding_index, executor}))
  end

  defp index_heard do
    receive do
      {:coding_index, _} -> index_heard()
    after
      0 -> :ok
    end
  end

  test "unverifiable startup files never reach the CLI or a settings acknowledgement", ctx do
    {first, grant} = draft(ctx.phone)
    assert {:ok, _} = Service.call(ctx.phone, grant)
    root = ctx.project
    settings = Path.join(root, ".mcp.json")
    outside = Path.join(Path.dirname(root), "outside.json")
    File.write!(outside, "{}")
    File.ln_s!(outside, settings)

    options =
      first
      |> Map.take(~w(agent folder_id))
      |> then(&request(ctx.phone, "options", &1))

    assert {:error, :config_unverifiable} = Service.call(ctx.phone, options)
    assert {:error, :config_unverifiable} = Service.call(ctx.phone, first)
    refute File.exists?(Path.join(root, "starts"))

    File.rename!(settings, settings <> ".removed")
    {_, r} = launch(ctx.phone)
    File.ln_s!(outside, settings)

    stop =
      request(ctx.desktop, "cancel", %{
        "turn_id" => r["turn_id"],
        "task_id" => r["task_id"],
        "expected_rev" => detail(ctx.desktop, r["task_id"])["revision"]
      })

    assert {:ok, _} = Service.call(ctx.desktop, stop)
    assert_receive {:coding_activity, _, _, :interrupted}, 15_000
    peek = request(ctx.phone, "configuration", %{"folder_id" => first["folder_id"]})
    assert {:error, :config_unverifiable} = Service.call(ctx.phone, peek)
    File.rename!(settings, settings <> ".removed-again")
    assert {:ok, %{"pending" => false}} = Service.call(ctx.phone, peek)
  end

  test "startup changes require an owner review before even a model or configuration probe runs",
       ctx do
    {first, r} = launch(ctx.phone)
    root = ctx.project
    File.mkdir_p!(Path.join(root, ".codex"))
    path = Path.join(root, ".codex/hooks.json")
    File.write!(path, ~s({"hooks":{}}))

    stop =
      request(ctx.desktop, "cancel", %{
        "turn_id" => r["turn_id"],
        "task_id" => r["task_id"],
        "expected_rev" => detail(ctx.desktop, r["task_id"])["revision"]
      })

    assert {:ok, _} = Service.call(ctx.desktop, stop)
    assert_receive {:coding_activity, _, _, :interrupted}, 15_000

    op =
      request(ctx.phone, "options", %{
        "agent" => "claude",
        "folder_id" => first["folder_id"]
      })

    check = fn _, _ -> flunk("the host ran a vendor process with unresolved settings") end
    s = %{ctx.phone | opts: Keyword.put(ctx.opts, :check, check)}
    assert {:error, :vendor_config_changed} = Service.call(s, op)
    peek = request(ctx.phone, "configuration", %{"folder_id" => first["folder_id"]})
    assert {:ok, %{"pending" => true}} = Service.call(s, peek)
    File.rename!(path, path <> ".removed")
    assert {:ok, %{"pending" => false, "changes" => []}} = Service.call(s, peek)
    assert %{"configuration_pending" => false} = detail(ctx.desktop, r["task_id"])
  end

  test "a manual restart waits for the last local writer and lets a second app answer", ctx do
    parent = self()

    server =
      start_supervised!(
        {Lifecycle,
         name: nil,
         coding_store: ctx.store,
         can_restart?: true,
         phone_check: fn -> :ok end,
         restart: fn ->
           send(parent, :safe_to_restart)
           :ok
         end}
      )

    {_, %{"task_id" => task, "turn_id" => turn}} = launch(ctx.phone)

    assert {:ok,
            %{
              "revision" => r,
              "count" => 1,
              "waiting" => 1,
              "runs" => [%{"agent" => "codex", "task_id" => ^task, "turn_id" => ^turn}]
            }} =
             Lifecycle.prepare_restart(:preview, server: server)

    assert {:ok, %{"status" => "deferred"}} =
             Lifecycle.prepare_restart({:defer, r}, server: server)

    assert %{"pending" => [card], "revision" => rev} = detail(ctx.desktop, task)

    answer =
      request(ctx.desktop, "answer", %{
        "task_id" => task,
        "turn_id" => turn,
        "expected_rev" => rev,
        "decision_id" => card["decision_id"],
        "choice_id" => hd(card["choices"])["id"],
        "digest" => card["digest"]
      })

    refute_received :safe_to_restart
    assert {:ok, %{"accepted" => true}} = Service.call(ctx.desktop, answer)
    assert_receive {:coding_activity, _, ^task, :completed}, 15_000
    assert_receive :safe_to_restart
    assert %{"last_result" => "completed", "pending" => []} = detail(ctx.desktop, task)
  end

  # What lets an app offer "Send again": the word is final, whatever still
  # arrives and whichever app asks.
  test "a request that never arrived starts nothing from then on, and its status says so", ctx do
    s = ctx.phone
    {start, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    assert {:error, :never_started} = asked(s, start["request_id"])
    assert {:error, :never_started} = Service.call(s, start)
    assert {:error, :never_started} = asked(s, start["request_id"])
    refute File.exists?(Path.join(ctx.project, "starts"))
    assert {:ok, %{"rows" => []}} = Service.call(s, request(s, "list"))

    # The home has this one, and it was no Send.
    assert {:error, :not_found} = asked(s, grant["request_id"])
    assert {:ok, %{"approved" => true}} = Service.call(s, grant)

    sent = %{start | "request_id" => "again"}
    assert {:ok, %{"task_id" => task} = r} = Service.call(s, sent)
    assert_receive {:coding_activity, _, ^task, :needs_input}, 15_000
    assert {:ok, %{"task_id" => ^task}} = asked(s, "again")

    # A Stop too: the one that comes after the word stops nothing.
    stop = %{"turn_id" => r["turn_id"], "task_id" => task, "expected_rev" => 1}
    stop = request(s, "cancel", stop)
    assert {:error, :never_started} = asked(s, stop["request_id"])
    assert {:error, :never_started} = Service.call(s, stop)
    assert {:ok, %{"task_id" => ^task, "status" => "needs_input"}} = asked(s, "again")
    assert File.read!(Path.join(ctx.project, "starts")) == "opened\n"

    # Another computer never had it, and is not asked to make it void.
    lookup = request(s, "status", %{"original_request_id" => "again"})
    other = %{s | executor_id: "studio_02"}
    assert {:error, :not_found} = Requests.once(other, lookup, fn _ -> flunk("was asked") end)
  end

  # A phone that turned its notices on since is another actor to the home.
  test "the word is for the request, not for the pairing that asks", ctx do
    s = ctx.phone
    {start, _} = launch(s)
    who = %{device: "phone", client: :phone, role: :primary, owner: "main", caller: :independent}
    {:ok, paired, _} = Service.open(who, Keyword.put(ctx.opts, :notice_pairing, "pairing_01"))
    assert {:ok, _} = Service.call(paired, request(paired, "continue", %{"expected_rev" => 0}))
    refute paired.actor == s.actor

    assert {:error, :not_found} = asked(paired, start["request_id"])
    assert {:error, :never_started} = asked(paired, "late")

    late = %{start | "request_id" => "late"}
    assert {:error, :never_started} = Requests.once(s, late, fn _ -> flunk("was passed on") end)
  end

  # The home had passed a Send on when its status overtook it on the link.
  test "a Send the computer made void is refused there before it is prepared", ctx do
    s = %{ctx.phone | opts: Keyword.put(ctx.opts, :prepare, fn _, _, _ -> flunk("prepared") end)}
    {start, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    id = start["request_id"]
    test = self()

    held = fn _ ->
      send(test, {:claimed, self()})
      assert_receive :arrive, 15_000
      Execution.start(s, start)
    end

    sent = Task.async(fn -> Requests.once(s, start, held) end)
    assert_receive {:claimed, pid}, 15_000
    assert {:error, :never_started} = asked(s, id)
    send(pid, :arrive)
    assert {:error, :never_started} = Task.await(sent, 15_000)
    assert {:error, :never_started} = asked(s, id)
  end

  # One transaction of the store decides between a Send and its status.
  test "a Send admitted between the look for its record and the void keeps its record", ctx do
    s = ctx.phone
    {start, %{"task_id" => task}} = launch(s)
    void = {:turn, {:void, s.home, s.actor, start["request_id"]}}
    assert {:ok, %{task_id: ^task}} = MachineStore.operation(void, server: ctx.store)

    # The home holds its receipt, so a computer that lost its own (a store
    # put back from an older copy) does not make it one that never started.
    lookup = request(s, "status", %{"original_request_id" => start["request_id"]})
    forgot = fn _ -> {:error, :never_started} end
    assert {:error, :not_found} = Requests.once(s, lookup, forgot)
    assert {:ok, %{"task_id" => ^task}} = asked(s, start["request_id"])
  end

  test "a Stop's status is known on the home's own computer too", ctx do
    s = ctx.phone
    {_, %{"task_id" => task, "turn_id" => turn}} = launch(s)
    stop = %{"task_id" => task, "turn_id" => turn, "expected_rev" => detail(s, task)["revision"]}
    stop = request(s, "cancel", stop)
    assert {:ok, %{"status" => "stopping"} = reply} = Service.call(s, stop)
    assert {:ok, ^reply} = Service.call(s, stop)
    assert_receive {:coding_activity, _, ^task, :interrupted}, 15_000

    assert {:ok, %{"task_id" => ^task, "turn_id" => ^turn, "status" => status}} =
             asked(s, stop["request_id"])

    assert status in ~w(stopping stopped)
  end

  test "a Send still being prepared is unknown until it has a record, or is given up", ctx do
    test = self()

    held = fn task, request, opts ->
      send(test, {:preparing, self()})

      receive do
        :go -> CodingDriver.prepare(task, request, opts)
        :refuse -> {:error, :launch_failed}
      after
        15_000 -> flunk("the test never let the Send go on")
      end
    end

    s = %{ctx.phone | opts: Keyword.put(ctx.opts, :prepare, held)}
    {start, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)

    for {id, word} <- [{"first", :refuse}, {"second", :go}] do
      sent = Task.async(fn -> Service.call(s, %{start | "request_id" => id}) end)
      assert_receive {:preparing, pid}, 15_000
      assert {:error, :outcome_unknown} = asked(s, id)
      send(pid, word)

      case {word, Task.await(sent, 15_000)} do
        {:refuse, {:error, :launch_failed}} ->
          assert {:error, :never_started} = asked(s, id)

        {:go, {:ok, %{"task_id" => task}}} ->
          assert {:ok, %{"task_id" => ^task}} = asked(s, id)
          assert_receive {:coding_activity, _, ^task, :needs_input}, 15_000
      end
    end
  end

  test "a dropped receipt recovers the same turn and a second app answers its only live request",
       ctx do
    s = ctx.phone
    {start, receipt} = launch(s)
    assert {:ok, ^receipt} = Service.call(s, start)
    assert {:error, :request_conflict} = Service.call(s, %{start | "text" => "new"})
    lookup = request(s, "status", %{"original_request_id" => start["request_id"]})
    assert {:ok, %{"task_id" => task, "status" => "needs_input"}} = Service.call(s, lookup)
    assert task == receipt["task_id"]
    assert {:ok, %{"rows" => [%{"task_id" => ^task}]}} = Service.call(s, request(s, "list"))
    assert :ok = Service.revoke(s.device, s.opts)
    desktop = ctx.desktop
    assert %{"pending" => [card], "revision" => rev} = detail(desktop, task)
    assert card["detail"] == "make test"
    refute inspect(card) =~ "link-1"
    assert Enum.map(card["choices"], & &1["kind"]) == ~w(allow_once deny)

    action = %{
      "task_id" => task,
      "turn_id" => receipt["turn_id"],
      "expected_rev" => rev,
      "decision_id" => card["decision_id"],
      "choice_id" => hd(card["choices"])["id"],
      "digest" => card["digest"]
    }

    assert {:error, :continue_required} = Service.call(s, request(s, "answer", action))
    answer = request(desktop, "answer", action)

    assert {:error, :invalid_choice} =
             Service.call(desktop, %{answer | "choice_id" => "yes", "request_id" => "wrong"})

    assert {:ok, %{"accepted" => true}} = Service.call(desktop, answer)
    assert_receive {:coding_activity, _, ^task, :completed}, 15_000
    assert %{"pending" => [], "last_result" => "completed"} = detail(desktop, task)

    assert {:ok, %{"turns" => [%{"usage" => usage}]}} =
             Service.call(desktop, request(desktop, "details", %{"task_id" => task}))

    assert usage["output"] == 41 and usage["reasoning"] == 11
    refute inspect(usage) =~ "secret"
    refute Map.has_key?(detail(desktop, task), "usage")
    assert File.read!(Path.join(ctx.project, "starts")) == "opened\n"

    assert [%{"type" => "answer", "ref" => "link-1", "choice" => "yes"}] =
             ctx.project
             |> Path.join("answers")
             |> File.read!()
             |> String.split("\n", trim: true)
             |> Enum.map(&Jason.decode!/1)
  end

  # Whether the store was asked since the last look if a card is a terminal's.
  defp asked_of_terminals?(ctx) do
    delivered = :erlang.trace_delivered(ctx.store)
    assert_receive {:trace_delivered, _store, ^delivered}, 10_000
    Enum.any?(traced([]), &match?({:sql, :operation, [{:turn, {:terminal, {:asked, _, _}}}]}, &1))
  end

  defp traced(calls) do
    receive do
      {:trace, _store, :receive, {:"$gen_call", _from, call}} -> traced([call | calls])
      {:trace, _store, :receive, _other} -> traced(calls)
    after
      0 -> calls
    end
  end

  # No request of a terminal waits beside a turn that Fermix runs.
  test "an answer to a card of a turn Fermix runs asks nothing about terminals", ctx do
    s = ctx.desktop
    {_, %{"task_id" => task, "turn_id" => turn}} = launch(ctx.phone)
    assert %{"pending" => [card], "revision" => rev} = detail(s, task)

    answer =
      request(s, "answer", %{
        "task_id" => task,
        "turn_id" => turn,
        "expected_rev" => rev,
        "decision_id" => card["decision_id"],
        "choice_id" => hd(card["choices"])["id"],
        "digest" => card["digest"]
      })

    1 = :erlang.trace(ctx.store, true, [:receive])
    assert {:ok, %{"accepted" => true}} = Service.call(s, answer)
    refute asked_of_terminals?(ctx)
    assert_receive {:coding_activity, _, ^task, :completed}, 15_000

    # The question itself would have been seen.
    assert {:ok, false} = TerminalCards.terminals?(s, task, card["decision_id"])
    assert asked_of_terminals?(ctx)
  end

  test "the durable inbox outlives the socket, closes old questions, then marks what an app showed as read",
       ctx do
    {_, r} = launch(ctx.phone)
    task = r["task_id"]
    inbox = request(ctx.desktop, "inbox")

    assert {:ok, %{"entries" => [%{"kind" => "request", "task_id" => ^task} = waiting]}} =
             Service.call(ctx.desktop, inbox)

    assert %{"revision" => rev} = detail(ctx.phone, task)

    assert {:ok, _} =
             Service.call(
               ctx.phone,
               request(ctx.phone, "cancel", %{
                 "turn_id" => r["turn_id"],
                 "task_id" => task,
                 "expected_rev" => rev
               })
             )

    assert_receive {:coding_activity, _, ^task, :interrupted}, 15_000

    assert {:ok, %{"entries" => [%{"status" => "stopped"} = finished], "notice_cursor" => cursor}} =
             Service.call(ctx.desktop, inbox)

    assert finished["notice_id"] != waiting["notice_id"]
    read = request(ctx.desktop, "read", %{"through" => cursor, "task_id" => task})
    assert {:ok, %{"read" => 1}} = Service.call(ctx.desktop, read)

    assert {:ok, %{"entries" => [], "sessions" => 0}} =
             Service.call(ctx.phone, request(ctx.phone, "inbox"))
  end

  test "a notice names its session as the list does, and none while its computer is away",
       ctx do
    {start, r} = launch(ctx.phone)
    task = r["task_id"]
    stop = %{"turn_id" => r["turn_id"], "task_id" => task}
    revision = fn -> detail(ctx.phone, task)["revision"] end

    assert {:ok, _} =
             Service.call(
               ctx.phone,
               request(ctx.phone, "cancel", Map.put(stop, "expected_rev", revision.()))
             )

    assert_receive {:coding_activity, _, ^task, :interrupted}, 15_000
    name = %{"task_id" => task, "expected_rev" => revision.(), "title" => "Checkout fix"}
    assert {:ok, _} = Service.call(naming(ctx.phone, ctx), request(ctx.phone, "update", name))
    d = ctx.desktop

    assert {:ok, %{"entries" => [notice]}} = Service.call(d, request(d, "inbox"))

    assert {notice["task_id"], notice["status"], notice["title"]} ==
             {task, "stopped", "Checkout fix"}

    assert {:ok, %{"rows" => [row]}} = Service.call(d, request(d, "list"))
    drawn = ~w(title folder_name project_label agent)
    assert Map.take(notice, drawn) == Map.take(row, drawn)
    assert notice["unread"] == row["unread_count"]

    assert %{"last_result" => "stopped"} = detail(ctx.phone, task)
    details = request(d, "details", %{"task_id" => task})
    assert {:ok, %{"turns" => [%{"status" => "stopped"}]}} = Service.call(d, details)
    lookup = request(ctx.phone, "status", %{"original_request_id" => start["request_id"]})
    assert {:ok, %{"status" => "stopped"}} = Service.call(ctx.phone, lookup)
    again = request(ctx.phone, "cancel", Map.put(stop, "expected_rev", revision.()))
    assert {:ok, %{"status" => "stopped"}} = Service.call(ctx.phone, again)
    fetch = request(d, "notice", %{"notice_id" => notice["notice_id"]})
    assert {:ok, %{"title" => "Checkout fix", "kind" => "stopped"}} = Service.call(d, fetch)

    linked = Map.put(d, :peer, %{connected: false})

    assert {:ok, %{"entries" => [elsewhere], "delayed" => true}} =
             Service.call(linked, request(linked, "inbox"))

    unnamed = %{"title" => nil, "folder_name" => nil, "project_label" => nil}
    assert elsewhere == Map.merge(notice, unnamed)
  end

  test "an answer race has one winner and no outcome or request can be replayed as a second write",
       ctx do
    {_, r} = launch(ctx.phone)
    %{"pending" => [card], "revision" => rev} = detail(ctx.phone, r["task_id"])

    replies =
      for s <- [ctx.phone, ctx.desktop] do
        op =
          request(s, "answer", %{
            "task_id" => r["task_id"],
            "turn_id" => r["turn_id"],
            "expected_rev" => rev,
            "decision_id" => card["decision_id"],
            "digest" => card["digest"],
            "choice_id" => List.last(card["choices"])["id"]
          })

        Task.async(fn -> Service.call(s, op) end)
      end

    results = Enum.map(replies, &Task.await(&1, 15_000))
    assert Enum.count(results, &match?({:ok, %{"accepted" => true}}, &1)) == 1
    assert Enum.count(results, &match?({:error, _}, &1)) == 1
    assert_receive {:coding_activity, _, _, :completed}, 15_000

    assert [_one] =
             File.read!(Path.join(ctx.project, "answers")) |> String.split("\n", trim: true)
  end

  test "loss of a live owner expires its card, fences uncertainty and never restarts the turn",
       ctx do
    {_, r} = launch(ctx.phone)
    %{"pending" => [card], "revision" => rev} = detail(ctx.phone, r["task_id"])

    [{pid, _}] =
      Registry.lookup(
        ctx.opts[:active],
        {ctx.phone.home, ctx.phone.executor_id, "main", r["task_id"]}
      )

    Process.exit(pid, :kill)
    assert_receive {:coding_activity, _, _, :unknown}, 15_000
    assert %{"last_result" => "unknown", "pending" => []} = detail(ctx.desktop, r["task_id"])

    old =
      request(ctx.desktop, "answer", %{
        "task_id" => r["task_id"],
        "turn_id" => r["turn_id"],
        "expected_rev" => rev,
        "decision_id" => card["decision_id"],
        "choice_id" => hd(card["choices"])["id"],
        "digest" => card["digest"]
      })

    assert {:error, _} = Service.call(ctx.desktop, old)
    assert File.read!(Path.join(ctx.project, "starts")) == "opened\n"
    refute File.exists?(Path.join(ctx.project, "answers"))
  end

  test "a folder revocation while waiting prevents any answer and terminates just that turn",
       ctx do
    {start, r} = launch(ctx.phone)
    op = request(ctx.phone, "ungrant", %{"folder_id" => start["folder_id"], "expected_rev" => 2})
    assert {:ok, %{"approved" => false}} = Service.call(ctx.phone, op)
    assert_receive {:coding_activity, _, _, :interrupted}, 15_000

    assert {:error, :access_required} =
             Service.call(ctx.desktop, request(ctx.desktop, "open", %{"task_id" => r["task_id"]}))

    refute File.exists?(Path.join(ctx.project, "answers"))
  end

  test "a grant covers a folder inside it, and removing it stops a turn waiting there", ctx do
    s = ctx.phone
    File.mkdir_p!(Path.join(ctx.project, "app"))
    {_, grant} = draft(s)
    assert {:ok, %{"approved" => true, "folder_id" => work}} = Service.call(s, grant)
    browse = request(s, "folders", %{"parent_id" => work})

    assert {:ok, %{"folders" => [%{"name" => "app", "folder_id" => app, "approved" => true}]}} =
             Service.call(s, browse)

    start = %{
      "text" => "one confidential instruction",
      "intent" => "start",
      "agent" => "codex",
      "folder_id" => app,
      "expected_rev" => 0
    }

    assert {:ok, %{"task_id" => task}} = Service.call(s, request(s, "turn", start))
    assert_receive {:coding_activity, _, ^task, :needs_input}, 15_000
    op = request(s, "ungrant", %{"folder_id" => work, "expected_rev" => 2})
    assert {:ok, %{"approved" => false}} = Service.call(s, op)
    assert_receive {:coding_activity, _, ^task, :interrupted}, 15_000
  end

  test "the home revokes pairing and pending consent even when discovery is down", ctx do
    s = ctx.phone
    {:ok, _} = Registry.register(ctx.opts[:registry], :clients, s.device)
    assert :ok = stop_supervised(Index)
    assert {:ok, :pending} = Repo.coding({:begin_continue, s, "late"}, server: s.repo)
    assert {:ok, :pending} = Repo.coding({:begin_continue, s, "later"}, server: s.repo)
    assert :ok = Service.revoke(s.device, s.opts)
    assert_receive :coding_revoked
    refute Service.permitted?(s)
    assert Service.permitted?(ctx.desktop)

    for token <- ["late", "later"],
        do:
          assert(
            {:error, :not_authorized} =
              Repo.coding({:grant_device, s, token}, server: s.repo)
          )
  end

  test "a Continue that came to nothing leaves no pending consent, and ends no other", ctx do
    s = ctx.phone
    repo = [server: s.repo]
    for token <- ["a", "b"], do: {:ok, :pending} = Repo.coding({:begin_continue, s, token}, repo)
    assert {:ok, :ended} = Repo.coding({:end_continue, s, "a"}, repo)
    assert {:ok, false} = Repo.coding({:continuing, s, "a"}, repo)
    assert {:ok, true} = Repo.coding({:continuing, s, "b"}, repo)
    assert {:ok, :granted} = Repo.coding({:grant_device, s, "b"}, repo)
    assert {:ok, false} = Repo.coding({:continuing, s, "b"}, repo)
  end

  test "disabling Code interrupts its managed worker even when discovery is down", ctx do
    {_, r} = launch(ctx.phone)
    task = r["task_id"]
    assert :ok = stop_supervised(Index)
    assert :ok = Service.disable(ctx.opts)
    assert_receive {:coding_activity, _, ^task, :interrupted}, 15_000
    refute File.exists?(Path.join(ctx.project, "answers"))
  end

  test "explicit pairing revocation clears the device only, then disabling Code stops new observation and writers",
       ctx do
    {_, r} = launch(ctx.phone)
    index = ctx.opts[:index]
    assert :ok = Service.revoke(ctx.phone.device, ctx.opts)
    assert map_size(Index.status(index)) > 0
    refute Service.permitted?(ctx.phone)
    assert Service.permitted?(ctx.desktop)
    assert %{"activity" => "needs_answer"} = detail(ctx.desktop, r["task_id"])
    assert :ok = Service.disable(ctx.opts)
    assert Index.status(index) == %{}
    assert_receive {:coding_activity, _, _, :interrupted}, 15_000
    refute File.exists?(Path.join(ctx.project, "answers"))
  end

  test "a one-shot run is admitted where a terminal works in a session, and locks the folder for the next",
       ctx do
    s = ctx.phone
    {_, grant} = draft(s)
    {:ok, _} = Service.call(s, grant)
    {:ok, rows} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(rows, &(&1.vendor == "codex"))
    {:ok, folder} = Folders.folder(ctx.project, source, ctx.opts)

    record =
      Map.merge(folder, %{
        native_id: "outside",
        agent: "codex",
        source: "cli",
        holder: "external",
        updated_at: 1
      })

    assert {:ok, 1} =
             MachineStore.operation({:catalog, {:page, source, [record], nil, :complete}},
               server: ctx.store
             )

    once = %{
      source: :one_shot,
      limit: 2,
      expected_rev: 0,
      actor: "chat",
      generation: "one",
      action: "run",
      holder: "one",
      home: s.home,
      digest: "x",
      request_id: "one",
      roots: [ctx.project]
    }

    assert {:ok, {:new, "one"}} = MachineStore.operation({:reserve, once}, server: ctx.store)
    next = %{once | holder: "two", request_id: "two", generation: "two"}

    assert {:error, {:workspace_locked, _}} =
             MachineStore.operation({:reserve, next}, server: ctx.store)
  end

  test "opening a Claude session reads who holds it, at once and until Close", ctx do
    s = ctx.phone
    {_, grant} = draft(s)
    {:ok, _} = Service.call(s, grant)
    {:ok, rows} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(rows, &(&1.vendor == "claude"))
    {:ok, folder} = Folders.folder(ctx.project, source, ctx.opts)
    fields = %{native_id: "outside", agent: "claude", source: "cli", holder: "external"}
    record = Map.merge(folder, Map.put(fields, :updated_at, 1))
    page = {:catalog, {:page, source, [record], nil, :complete}}
    assert {:ok, 1} = MachineStore.operation(page, server: ctx.store)
    test = self()

    shown =
      start_supervised!(
        {Shown,
         name: nil,
         harness: "claude",
         store: ctx.store,
         registry: ctx.opts[:registry],
         task_supervisor: start_supervised!(Task.Supervisor),
         holds: fn "claude", _opts ->
           send(test, {:listed, self()})
           {:ok, ClaudeHost.holds([])}
         end,
         every_ms: 600_000}
      )

    s = %{s | opts: Keyword.put(s.opts, :shown, shown)}

    assert {:ok, %{"rows" => [%{"task_id" => id, "activity" => "open_elsewhere"}]}} =
             Service.call(s, request(s, "list"))

    assert %{"activity" => "open_elsewhere"} = detail(s, id)
    assert_receive {:listed, reader}
    ref = Process.monitor(reader)
    assert_receive {:DOWN, ^ref, :process, ^reader, _}
    assert %{"holder" => "idle", "activity" => "idle"} = detail(s, id)
    assert_receive {:listed, _}
    assert {:ok, _} = Service.call(s, request(s, "close", %{"task_id" => id}))
    assert %{leases: leases} = :sys.get_state(shown)
    assert leases == %{}
  end

  test "an open Claude session's new lines reach coding_live under history's IDs until Close",
       ctx do
    s = ctx.phone
    {_, grant} = draft(s)
    {:ok, _} = Service.call(s, grant)
    {:ok, rows} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(rows, &(&1.vendor == "claude"))
    {:ok, folder} = Folders.folder(ctx.project, source, ctx.opts)
    profile = Path.join(ctx.opts[:os_home], "claude-profile")
    native = "70000000-0000-4000-8000-0000000000b2"
    path = Path.join([profile, "projects", "work", native <> ".jsonl"])
    File.mkdir_p!(Path.dirname(path))
    line = &(Jason.encode!(Map.merge(&2, %{sessionId: native, uuid: &1})) <> "\n")
    File.write!(path, line.("u1", %{type: "user", message: %{content: "Fix the rounding"}}))
    fields = %{native_id: native, agent: "claude", source: "cli", holder: "external"}
    record = Map.merge(folder, Map.merge(fields, %{updated_at: 1, source_path: path}))
    page = {:catalog, {:page, source, [record], nil, :complete}}
    assert {:ok, 1} = MachineStore.operation(page, server: ctx.store)
    # The tail's timer never fires: its tick is delivered here.
    vendor = [claude_config_dir: profile, every_ms: :timer.hours(1)]
    s = %{s | opts: Keyword.put(s.opts, :vendor_opts, vendor)}
    assert {:ok, %{"rows" => [%{"task_id" => id}]}} = Service.call(s, request(s, "list"))
    assert %{"tail" => true} = detail(s, id)
    key = {:tail, s.home, s.executor_id, s.owner, s.actor, s.stream, id}
    assert [{tail, _}] = Registry.lookup(ctx.opts[:active], key)

    done = %{type: "assistant", message: %{content: [%{type: "text", text: "Done"}]}}
    File.write!(path, line.("a1", done), [:append])
    {token, _} = :sys.get_state(tail).tick
    send(tail, {:tick, token})

    # The read it starts hands the tail what it found, then ends.
    with {reader, _monitor, _kind} <- :sys.get_state(tail).reading do
      ref = Process.monitor(reader)
      assert_receive {:DOWN, ^ref, :process, ^reader, _}, 10_000
    end

    live = request(s, "live", %{"task_id" => id, "after_seq" => 0})

    assert {:ok,
            %{
              "items" => [%{"kind" => "reply", "text" => "Done", "item_id" => item}],
              "seq" => 1,
              "tail" => true
            }} =
             Service.call(s, live)

    assert {:ok, %{"items" => history}} =
             Service.call(s, request(s, "history", %{"task_id" => id}))

    assert Enum.any?(history, &(&1["item_id"] == item and &1["text"] == "Done"))

    ref = Process.monitor(tail)
    assert {:ok, _} = Service.call(s, request(s, "close", %{"task_id" => id}))
    assert_receive {:DOWN, ^ref, :process, ^tail, :normal}
    assert {:ok, %{"tail" => false}} = Service.call(s, live)
    elsewhere = Path.join(ctx.opts[:os_home], "other-profile")
    File.mkdir_p!(Path.join(elsewhere, "projects"))
    unread = %{s | opts: Keyword.put(s.opts, :vendor_opts, claude_config_dir: elsewhere)}
    refute Map.has_key?(detail(unread, id), "tail")
  end

  test "a native turn closes its own private trace and never attaches content", ctx do
    {_, r} = launch(ctx.phone)
    session = "harness_code_" <> r["turn_id"]
    TelemetryCapture.attach([[:fermix, :harness, :run_error]], session_id: session)
    rev = detail(ctx.desktop, r["task_id"])["revision"]
    attrs = %{"task_id" => r["task_id"], "turn_id" => r["turn_id"], "expected_rev" => rev}
    assert {:ok, _} = Service.call(ctx.desktop, request(ctx.desktop, "cancel", attrs))

    assert_receive {:telemetry, [:fermix, :harness, :run_error], _,
                    %{session_id: ^session, rail: "code", status: "interrupted"} = meta},
                   15_000

    refute Map.has_key?(meta, :parent_session)
    refute inspect(meta) =~ "confidential"
  end

  test "a stale steering revision cannot reach a provider and Stop sends a native interrupt first",
       ctx do
    script = ~S"""
    set -eu
    IFS= read -r line
    echo '{"type":"bound","native_id":"thread-b"}'
    IFS= read -r prompt
    echo '{"type":"started","native_turn":"turn-b"}'
    echo '{"type":"item","kind":"reply","item_id":"a1","phase":"final","text":"Looking"}'
    IFS= read -r update
    printf '%s\n' "$update" >> requests
    ref=${update#*'"ref":"'}
    echo '{"type":"accepted","control":"steer","ref":"'"${ref%%'"'*}"'"}'
    IFS= read -r stop
    printf '%s\n' "$stop" >> requests
    echo '{"type":"result","outcome":"interrupted"}'
    """

    make = fn task, _, _ ->
      {:ok,
       %{
         program: "/bin/sh",
         launch: CodingDriver.stays_up(),
         argv: ["-c", script],
         cwd: task.cwd,
         env: %{},
         interrupt: true,
         steer: true
       }}
    end

    s = %{ctx.phone | opts: Keyword.put(ctx.opts, :prepare, make)}
    {:ok, _} = Registry.register(ctx.opts[:registry], {:index, s.home, s.owner}, :desktop)
    {draft, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    assert {:ok, r} = Service.call(s, draft)
    assert_receive {:coding_activity, _, _, :running}, 15_000
    progressed(r["task_id"], 1)

    attrs = %{
      "turn_id" => r["turn_id"],
      "task_id" => r["task_id"],
      "expected_rev" => r["revision"]
    }

    good = request(s, "steer", Map.put(attrs, "text", "also test"))

    assert {:error, {:stale_revision, _}} =
             Service.call(s, %{good | "expected_rev" => 77, "request_id" => "stale"})

    assert {:ok, %{"accepted" => true}} = Service.call(s, good)
    assert {:ok, _} = Service.call(s, request(s, "cancel", attrs))
    assert_receive {:coding_activity, _, _, :interrupted}, 15_000

    assert [%{"type" => "steer", "text" => "also test"}, %{"type" => "interrupt"}] =
             Path.join(ctx.project, "requests")
             |> File.read!()
             |> String.split("\n", trim: true)
             |> Enum.map(&Jason.decode!/1)
  end

  # Its app may offer the words again at once only if it hears that nothing took
  # them: a word with no sentence reaches it as `operation_failed`, a maybe.
  test "a control sent as its turn ends is refused by the turn's end", ctx do
    script = ~S"""
    set -eu
    IFS= read -r open
    echo '{"type":"bound","native_id":"thread-l"}'
    IFS= read -r prompt
    echo '{"type":"started","native_turn":"turn-l"}'
    echo '{"type":"result","outcome":"completed"}'
    """

    make = fn task, _, _ ->
      {:ok,
       %{
         program: "/bin/sh",
         launch: CodingDriver.stays_up(),
         argv: ["-c", script],
         cwd: task.cwd,
         env: %{},
         interrupt: true,
         steer: true
       }}
    end

    s = %{ctx.phone | opts: Keyword.put(ctx.opts, :prepare, make)}
    {:ok, _} = Registry.register(ctx.opts[:registry], {:index, s.home, s.owner}, :desktop)
    {draft, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    assert {:ok, r} = Service.call(s, draft)
    assert_receive {:coding_activity, _, _, :completed}, 15_000

    attrs = %{
      "turn_id" => r["turn_id"],
      "task_id" => r["task_id"],
      "expected_rev" => r["revision"]
    }

    steer = request(s, "steer", Map.put(attrs, "text", "also test"))
    assert {:error, :already_terminal} = Service.call(s, steer)
    assert %{code: "already_terminal"} = Protocol.error("late", :already_terminal)

    other = request(s, "steer", Map.merge(attrs, %{"text" => "also test", "turn_id" => "other"}))
    assert {:error, :wrong_turn} = Service.call(s, other)
  end

  test "a control whose turn's owner died while it held it may have been taken", ctx do
    registry = ctx.opts[:active]
    control = %{"type" => "coding_steer", "task_id" => "lost", "turn_id" => "turn"}

    for {why, word} <- [normal: :inactive, shutdown: :outcome_unknown] do
      key = {ctx.phone.home, ctx.phone.executor_id, ctx.phone.owner, "lost"}
      test = self()

      owner =
        start_supervised!(
          {Task,
           fn ->
             {:ok, _} = Registry.register(registry, key, nil)
             send(test, :owns)

             receive do
               {:"$gen_call", _from, {:control, _, "turn", ^control}} -> exit(why)
             end
           end},
          id: why,
          restart: :temporary
        )

      ref = Process.monitor(owner)
      assert_receive :owns
      assert {:error, ^word} = Live.control(ctx.phone, control)
      assert_receive {:DOWN, ^ref, :process, ^owner, ^why}
    end
  end

  test "an accepted steering message shows in the live view where it was sent, on both apps",
       ctx do
    script = ~S"""
    set -eu
    IFS= read -r open
    echo '{"type":"bound","native_id":"thread-s"}'
    IFS= read -r prompt
    echo '{"type":"started","native_turn":"turn-s"}'
    echo '{"type":"item","kind":"reply","item_id":"a1","phase":"final","text":"Looking"}'
    IFS= read -r steer
    ref=${steer#*'"ref":"'}
    echo '{"type":"accepted","control":"steer","ref":"'"${ref%%'"'*}"'"}'
    echo '{"type":"item","kind":"user","text":"not the owner"}'
    echo '{"type":"item","kind":"reply","item_id":"a2","phase":"final","text":"Also testing"}'
    IFS= read -r stop
    echo '{"type":"result","outcome":"interrupted"}'
    """

    make = fn task, _, _ ->
      {:ok,
       %{
         program: "/bin/sh",
         launch: CodingDriver.stays_up(),
         argv: ["-c", script],
         cwd: task.cwd,
         env: %{},
         interrupt: true,
         steer: true
       }}
    end

    s = %{ctx.phone | opts: Keyword.put(ctx.opts, :prepare, make)}
    {:ok, _} = Registry.register(ctx.opts[:registry], {:index, s.home, s.owner}, :desktop)
    {draft, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    assert {:ok, r} = Service.call(s, draft)
    progressed(r["task_id"], 2)

    attrs = %{
      "turn_id" => r["turn_id"],
      "task_id" => r["task_id"],
      "expected_rev" => r["revision"]
    }

    steer = request(s, "steer", Map.put(attrs, "text", "also test"))
    assert {:ok, %{"accepted" => true}} = Service.call(s, steer)
    progressed(r["task_id"], 4)

    for app <- [ctx.phone, ctx.desktop] do
      live = request(app, "live", %{"task_id" => r["task_id"], "after_seq" => 0})
      assert {:ok, %{"items" => items}} = Service.call(app, live)

      assert [
               {"user", draft["text"], 1},
               {"reply", "Looking", 2},
               {"user", "also test", 3},
               {"reply", "Also testing", 4}
             ] == Enum.map(items, &{&1["kind"], &1["text"], &1["seq"]})

      # Every item names the turn, the message that started it too.
      assert [ref] = items |> Enum.map(& &1["turn_ref"]) |> Enum.uniq()
      assert is_binary(ref)
    end

    assert {:ok, _} = Service.call(s, request(s, "cancel", attrs))
    assert_receive {:coding_activity, _, _, :interrupted}, 15_000
  end

  test "a list hears that a turn started running, and Stop still takes the receipt's revision",
       ctx do
    # The worker binds only after the test has read the list of a starting turn.
    script = ~S"""
    set -eu
    IFS= read -r open
    n=0
    until [ -e go ]; do
      n=$((n + 1))
      [ "$n" -le 1200 ] || exit 1
      sleep 0.05
    done
    echo '{"type":"bound","native_id":"thread-r"}'
    IFS= read -r prompt
    IFS= read -r stop
    echo '{"type":"result","outcome":"interrupted"}'
    """

    make = fn task, _, _ ->
      {:ok,
       %{
         program: "/bin/sh",
         launch: CodingDriver.stays_up(),
         argv: ["-c", script],
         cwd: task.cwd,
         env: %{},
         interrupt: true
       }}
    end

    s = %{ctx.phone | opts: Keyword.put(ctx.opts, :prepare, make)}
    {draft, grant} = draft(s)
    assert {:ok, _} = Service.call(s, grant)
    assert {:ok, r} = Service.call(s, draft)

    assert {:ok, %{"rows" => [starting], "change_cursor" => cursor}} =
             Service.call(s, request(s, "list"))

    # A starting turn reads running too; only one under way takes steering.
    assert starting["activity"] == "running" and starting["revision"] == r["revision"]
    refute "steer" in starting["allowed_actions"]
    assert "history" in starting["allowed_actions"]
    File.write!(Path.join(ctx.project, "go"), "")
    assert_receive {:coding_activity, _, _, :running}, 15_000

    assert {:ok, %{"rows" => [running], "removed" => []}} =
             Service.call(s, request(s, "changes", %{"cursor" => cursor}))

    assert {running["task_id"], running["activity"], running["revision"]} ==
             {r["task_id"], "running", r["revision"]}

    assert "steer" in running["allowed_actions"] and "history" in running["allowed_actions"]

    attrs = %{
      "turn_id" => r["turn_id"],
      "task_id" => r["task_id"],
      "expected_rev" => r["revision"]
    }

    assert {:ok, %{"status" => "stopping"}} = Service.call(s, request(s, "cancel", attrs))
    assert_receive {:coding_activity, _, _, :interrupted}, 15_000
  end

  # Positions arrive coalesced; wait for the one that covers `seq`.
  defp progressed(task, seq) do
    Enum.reduce_while(1..8, nil, fn _, _ ->
      assert_receive {:coding_progress, _, ^task, at}, 15_000
      if at >= seq, do: {:halt, at}, else: {:cont, at}
    end)
    |> then(&assert(&1 >= seq))
  end

  defp project(ctx) do
    s = ctx.phone
    {turn, grant} = draft(s)
    assert {:ok, %{"approved" => true}} = Service.call(s, grant)

    assert {:ok, %{"projects" => [%{"project_id" => automatic}]}} =
             Service.call(s, request(s, "projects"))

    create =
      request(s, "project_create", %{
        "expected_rev" => 0,
        "label" => "Website",
        "folder_id" => grant["folder_id"]
      })

    # Approving the folder made its project, which the owner names here.
    assert {:ok, %{"project_id" => ^automatic, "revision" => 2}} = Service.call(s, create)
    assert {:ok, %{"project_id" => ^automatic, "revision" => 2}} = Service.call(s, create)
    {Map.merge(turn, %{"project_id" => automatic, "project_revision" => 2}), automatic}
  end

  test "a new project on a folder the owner has made theirs is a second one", ctx do
    s = ctx.phone
    {turn, first} = project(ctx)
    create = %{"expected_rev" => 0, "label" => "Blog", "folder_id" => turn["folder_id"]}

    assert {:ok, %{"project_id" => second, "revision" => 1}} =
             Service.call(s, request(s, "project_create", create))

    refute second == first
    assert {:ok, %{"projects" => projects}} = Service.call(s, request(s, "projects"))

    assert Map.new(projects, &{&1["project_id"], &1["label"]}) ==
             %{first => "Website", second => "Blog"}
  end

  # Its sessions carry that ID, and so does one started in its terminal: under
  # another they would belong to no project, and none would keep a recap.
  test "a project made again on a folder whose own was removed is that folder's own", ctx do
    s = ctx.phone
    {turn, own} = project(ctx)
    make = &request(s, "project_create", %{"expected_rev" => 0, "label" => &1, "folder_id" => &2})
    assert {:ok, %{"project_id" => second}} = Service.call(s, make.("Blog", turn["folder_id"]))
    remove = request(s, "project_remove", %{"project_id" => own, "expected_rev" => 2})
    assert {:ok, _} = Service.call(s, remove)

    again = make.("Storefront", turn["folder_id"])
    assert {:ok, %{"project_id" => ^own, "revision" => 1}} = Service.call(s, again)
    assert {:ok, %{"projects" => projects}} = Service.call(s, request(s, "projects"))

    assert Map.new(projects, &{&1["project_id"], &1["label"]}) ==
             %{own => "Storefront", second => "Blog"}
  end

  test "a computer's projects revision moves with its projects reply, and with nothing else",
       ctx do
    s = ctx.phone

    read = fn ->
      assert {:ok, reply} = Service.call(s, request(s, "projects"))
      {:ok, _, %{targets: targets}} = Service.targets(s)
      assert [own] = Enum.filter(targets, &(&1.executor_id == s.executor_id))
      assert own.projects_rev == reply["projects_rev"]
      reply
    end

    bare = read.()
    {:ok, _} = Registry.register(s.opts[:registry], :code_targets, nil)
    {_turn, id} = project(ctx)
    # Every app is told to look once the grant and once the name is kept.
    for _ <- 1..2, do: assert_received(:coding_targets)
    named = read.()
    refute named["projects_rev"] == bare["projects_rev"]
    assert read.() == named

    # What another computer holds is no news here, and has a word of its own.
    other = %{s | executor_id: "studio"}
    at = &Repo.coding({:projects, {:rev, &1}}, server: s.repo)
    assert {:ok, empty} = at.(other)

    folder = %{
      folder_id: "f1",
      folder_revision: 1,
      project_id: "elsewhere",
      name: "orchard",
      worktree_name: nil
    }

    assert {:ok, _} = Repo.coding({:projects, {:discover, other, folder}}, server: s.repo)
    assert {:ok, rev} = at.(other)
    refute rev == empty
    assert read.() == named

    rename = %{"project_id" => id, "expected_rev" => 2, "label" => "Storefront"}
    assert {:ok, _} = Service.call(s, request(s, "project_rename", rename))
    assert_received :coding_targets
    refute read.()["projects_rev"] == named["projects_rev"]
    assert {:ok, ^rev} = at.(other)
  end

  test "project labels, actionable state and unread counts travel with the task on both apps",
       ctx do
    {turn, project} = project(ctx)
    assert {:ok, %{"task_id" => id, "turn_id" => turn_id}} = Service.call(ctx.phone, turn)
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000

    for app <- [ctx.phone, ctx.desktop] do
      assert {:ok, %{"rows" => [row]}} = Service.call(app, request(app, "list"))
      assert row["project_id"] == project and row["project_label"] == "Website"
      assert row["active_turn_id"] == turn_id
      assert row["needs_input"] and row["unread_count"] == 0
      assert "answer" in row["allowed_actions"] and "cancel" in row["allowed_actions"]
      assert "history" in row["allowed_actions"]
      refute "turn" in row["allowed_actions"]
      refute "steer" in row["allowed_actions"]
      assert row["effective_model"] == detail(app, id)["effective_model"]
      refute inspect(row) =~ "make test"
      # The prompt names the session until the agent does, and nothing else.
      assert row["title"] == "one confidential instruction"
      refute inspect(Map.delete(row, "title")) =~ "one confidential"
    end

    view = detail(ctx.desktop, id)
    [card] = view["pending"]

    answer =
      request(ctx.desktop, "answer", %{
        "task_id" => id,
        "turn_id" => turn_id,
        "expected_rev" => view["revision"],
        "decision_id" => card["decision_id"],
        "choice_id" => hd(card["choices"])["id"],
        "digest" => card["digest"]
      })

    assert {:ok, %{"accepted" => true}} = Service.call(ctx.desktop, answer)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000

    assert {:ok, %{"entries" => [%{"unread" => 1} = entry], "notice_cursor" => cursor}} =
             Service.call(ctx.phone, request(ctx.phone, "inbox"))

    assert entry["project_label"] == "Website"
    assert {:ok, %{"rows" => [result]}} = Service.call(ctx.phone, request(ctx.phone, "list"))
    assert result["last_result"] == "completed" and result["unread_count"] == 1
    assert result["active_turn_id"] == nil and not result["needs_input"]
    assert "turn" in result["allowed_actions"] and "options" in result["allowed_actions"]
    refute "answer" in result["allowed_actions"]

    read = request(ctx.desktop, "read", %{"through" => cursor, "task_id" => id})
    assert {:ok, _} = Service.call(ctx.desktop, read)
    assert %{"project_label" => "Website", "unread_count" => 0} = detail(ctx.phone, id)
  end

  test "a project shortcut and a replay create one session with explicit membership before dispatch",
       ctx do
    {turn, project} = project(ctx)

    assert {:ok, %{"project_id" => ^project, "task_id" => id} = receipt} =
             Service.call(ctx.phone, turn)

    assert {:ok, ^receipt} = Service.call(ctx.phone, turn)
    all = request(ctx.desktop, "list")
    filtered = Map.put(all, "project_id", project)

    assert {:ok, %{"rows" => [%{"task_id" => ^id, "project_id" => ^project}]}} =
             Service.call(ctx.desktop, filtered)

    assert {:ok, %{"rows" => [%{"task_id" => ^id, "project_id" => ^project}]}} =
             Service.call(ctx.desktop, all)

    assert {:ok, %{"rows" => []}} = Service.call(ctx.desktop, Map.put(all, "filter", "ungrouped"))
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000

    stop =
      request(ctx.desktop, "cancel", %{
        "task_id" => id,
        "turn_id" => receipt["turn_id"],
        "expected_rev" => detail(ctx.desktop, id)["revision"]
      })

    assert {:ok, _} = Service.call(ctx.desktop, stop)
    assert_receive {:coding_activity, _, ^id, :interrupted}, 15_000

    update =
      request(ctx.desktop, "update", %{
        "task_id" => id,
        "expected_rev" => detail(ctx.desktop, id)["revision"],
        "ungrouped" => true,
        "title" => "Manual label",
        "pinned" => true,
        "archived" => true
      })

    assert {:ok, %{"task_id" => ^id}} = Service.call(naming(ctx.desktop, ctx), update)
    assert [%{"threadId" => "session-A", "name" => "Manual label"}] = names(ctx)
    replay = request(ctx.phone, "status", %{"original_request_id" => turn["request_id"]})
    assert {:ok, %{"task_id" => ^id, "project_id" => ^project}} = Service.call(ctx.phone, replay)
    assert {:ok, %{"rows" => []}} = Service.call(ctx.desktop, filtered)

    assert {:ok,
            %{"rows" => [%{"project_id" => nil, "pinned" => true, "title" => "Manual label"}]}} =
             Service.call(
               ctx.desktop,
               Map.merge(all, %{"filter" => "ungrouped", "archived" => true})
             )
  end

  test "All infers one repository project and preserves the explicit task label across discovery",
       ctx do
    s = ctx.phone
    {start, receipt} = launch(s)

    assert {:ok, %{"projects" => [%{"project_id" => id}]}} =
             Service.call(s, request(s, "projects"))

    assert receipt["project_id"] == id
    detail = detail(s, receipt["task_id"])

    stop =
      request(s, "cancel", %{
        "task_id" => receipt["task_id"],
        "turn_id" => receipt["turn_id"],
        "expected_rev" => detail["revision"]
      })

    assert {:ok, _} = Service.call(s, stop)
    assert_receive {:coding_activity, _, _, :interrupted}, 15_000
    view = detail(s, receipt["task_id"])

    edit =
      request(s, "update", %{
        "task_id" => receipt["task_id"],
        "expected_rev" => view["revision"],
        "title" => "Mine"
      })

    assert {:ok, _} = Service.call(naming(s, ctx), edit)
    {:ok, all} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(all, &(&1.vendor == "codex"))
    {:ok, folder} = Folders.folder(ctx.project, source, ctx.opts)

    row =
      Map.merge(folder, %{
        native_id: "session-A",
        agent: "codex",
        source: "cli",
        title: "Vendor",
        holder: "idle",
        updated_at: 31
      })

    # The owner's label stays, so discovery has nothing to move.
    assert {:ok, 0} =
             MachineStore.operation({:catalog, {:page, source, [row], nil, :complete}},
               server: ctx.store
             )

    assert %{"title" => "Mine", "project_id" => ^id} = detail(s, receipt["task_id"])
    assert receipt["task_id"] == detail["task_id"]
    assert {:ok, %{"task_id" => task}} = Service.call(s, start)
    assert task == receipt["task_id"]
  end

  test "a session Fermix starts is titled from its prompt until the agent or the owner names it",
       ctx do
    s = ctx.phone
    {_start, receipt} = launch(s)
    id = receipt["task_id"]
    assert %{"title" => "one confidential instruction"} = detail(s, id)
    stop = %{"task_id" => id, "turn_id" => receipt["turn_id"]}
    stop = request(s, "cancel", Map.put(stop, "expected_rev", detail(s, id)["revision"]))
    assert {:ok, _} = Service.call(s, stop)
    assert_receive {:coding_activity, _, ^id, :interrupted}, 15_000
    {:ok, sources} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(sources, &(&1.vendor == "codex"))
    {:ok, folder} = Folders.folder(ctx.project, source, ctx.opts)

    discovered = fn title ->
      fields = %{native_id: "session-A", agent: "codex", source: "cli", holder: "idle"}
      row = Map.merge(folder, Map.merge(fields, %{title: title, updated_at: 31}))
      page = {:catalog, {:page, source, [row], nil, :complete}}
      MachineStore.operation(page, server: ctx.store)
    end

    # Until the agent names the session, the prompt's title stays.
    assert {:ok, 0} = discovered.(nil)
    assert %{"title" => "one confidential instruction"} = detail(s, id)
    assert {:ok, 1} = discovered.("Harvest totals")
    assert %{"title" => "Harvest totals"} = view = detail(s, id)
    rename = %{"task_id" => id, "expected_rev" => view["revision"], "title" => "Mine"}
    assert {:ok, _} = Service.call(naming(s, ctx), request(s, "update", rename))
    assert [%{"threadId" => "session-A", "name" => "Mine"}] = names(ctx)
    assert {:ok, 0} = discovered.("Later name")
    assert %{"title" => "Mine"} = detail(s, id)
  end

  test "a changed project blocks first Send and removal never creates an orphan", ctx do
    s = ctx.phone
    {turn, project} = project(ctx)

    rename =
      request(s, "project_rename", %{
        "project_id" => project,
        "expected_rev" => 2,
        "label" => "Storefront"
      })

    assert {:ok, %{"project_id" => ^project, "revision" => 3}} = Service.call(s, rename)
    assert {:error, {:stale_revision, 3}} = Service.call(s, turn)

    assert {:ok, %{"projects" => projects}} =
             Service.call(ctx.desktop, request(ctx.desktop, "projects"))

    assert %{"label" => "Storefront"} = Enum.find(projects, &(&1["project_id"] == project))
    remove = request(s, "project_remove", %{"project_id" => project, "expected_rev" => 3})
    assert {:ok, _} = Service.call(s, remove)

    assert {:error, :project_unavailable} =
             Service.call(s, %{turn | "request_id" => "again", "project_revision" => 3})

    assert {:ok, %{"rows" => []}} = Service.call(s, request(s, "list"))
    refute File.exists?(Path.join(ctx.project, "starts"))
  end

  @tag :own_worker
  test "even a valid project revision never grants a different checkout", ctx do
    s = ctx.phone
    {turn, _} = project(ctx)
    File.mkdir!(Path.join(Path.dirname(ctx.project), "other"))
    {:ok, %{"folders" => folders}} = Service.call(s, request(s, "folders"))
    other = Enum.find(folders, &(&1["name"] == "other"))

    assert {:ok, _} =
             Service.call(
               s,
               request(s, "grant", %{
                 "folder_id" => other["folder_id"],
                 "expected_rev" => other["revision"]
               })
             )

    assert {:error, :wrong_project} = Service.call(s, %{turn | "folder_id" => other["folder_id"]})
    refute File.exists?(Path.join([Path.dirname(ctx.project), other["name"], "starts"]))
    assert %{status: :stopped} = WorkerManager.status(ctx.opts[:worker])
  end

  defp stopped(ctx) do
    {_, r} = launch(ctx.phone)
    rev = detail(ctx.phone, r["task_id"])["revision"]

    assert {:ok, _} =
             Service.call(
               ctx.phone,
               request(ctx.phone, "cancel", %{
                 "task_id" => r["task_id"],
                 "turn_id" => r["turn_id"],
                 "expected_rev" => rev
               })
             )

    assert_receive {:coding_activity, _, _, :interrupted}, 15_000
    r["task_id"]
  end

  test "scoped file handles serve one checked version and never follow links or read private entries",
       ctx do
    task = stopped(ctx)
    s = ctx.phone
    attrs = %{"task_id" => task}
    file = Path.join(ctx.project, "notes.txt")
    # Two steps of a phone's.
    data = String.duplicate("private result", 3300)
    File.write!(file, data)
    File.write!(Path.join(ctx.project, ".env"), "sensitive")
    File.write!(Path.join(ctx.project, "credential.pem"), "private")
    File.ln_s!(file, Path.join(ctx.project, "alias"))
    assert {:ok, %{"files" => entries}} = Service.call(s, request(s, "files", attrs))
    names = Enum.map(entries, & &1["name"])
    assert "notes.txt" in names
    for bad <- [".git", ".env", "credential.pem", "alias"], do: refute(bad in names)
    refute inspect(entries) =~ ctx.project
    id = Enum.find(entries, &(&1["name"] == "notes.txt"))["file_id"]
    preview = Map.merge(attrs, %{"file_id" => id, "view" => "file"})
    assert {:error, _} = Service.call(ctx.desktop, request(ctx.desktop, "preview", preview))

    assert {:error, _} =
             Service.call(s, request(s, "preview", %{preview | "file_id" => "../../escape"}))

    assert {:ok,
            %{"blob_id" => blob, "mime" => "text/plain", "sha256" => hash, "size" => n} = open} =
             Service.call(s, request(s, "preview", preview))

    assert open["chunk_bytes"] == 45_000

    assert n == byte_size(data) and
             hash == Base.encode16(:crypto.hash(:sha256, data), case: :lower)

    fetch = Map.merge(attrs, %{"blob_id" => blob, "sha256" => hash, "offset" => 0})

    assert {:ok, %{"data" => part, "next_offset" => next}} =
             Service.call(s, request(s, "blob", fetch))

    assert next == 45_000 and binary_part(data, 0, next) == Base.decode64!(part)

    assert {:error, :invalid_offset} =
             Service.call(s, request(s, "blob", %{fetch | "offset" => next - 1}))

    File.write!(file, String.duplicate("x", byte_size(data)))

    assert {:error, :file_changed} =
             Service.call(s, request(s, "blob", %{fetch | "offset" => next}))
  end

  test "a screenshot keeps its MIME and digest, an SVG is text, binary data is refused and Close releases a reader",
       ctx do
    task = stopped(ctx)
    s = ctx.phone
    # A valid 1 by 1 grayscale PNG.
    image =
      Base.decode64!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="
      )

    File.write!(Path.join(ctx.project, "validation.png"), image)
    File.write!(Path.join(ctx.project, "broken.png"), <<0, 1, 2, 3>>)
    File.write!(Path.join(ctx.project, "mark.svg"), ~s(<svg xmlns="http://www.w3.org/2000/svg"/>))
    File.write!(Path.join(ctx.project, "packed.svg"), <<31, 139, 0, 255>>)
    attrs = %{"task_id" => task}
    assert {:ok, %{"files" => entries}} = Service.call(s, request(s, "files", attrs))

    open = fn name ->
      item = Enum.find(entries, &(&1["name"] == name))

      Service.call(
        s,
        request(s, "preview", Map.merge(attrs, %{"file_id" => item["file_id"], "view" => "file"}))
      )
    end

    assert {:error, :unsupported_format} = open.("broken.png")
    assert {:error, :unsupported_format} = open.("packed.svg")
    assert {:ok, %{"mime" => "text/plain"}} = open.("mark.svg")

    assert {:ok, %{"blob_id" => id, "sha256" => sha, "mime" => "image/png"}} =
             open.("validation.png")

    fetch = Map.merge(attrs, %{"blob_id" => id, "sha256" => sha, "offset" => 0})
    assert {:ok, _} = Service.call(s, request(s, "close", attrs))
    assert {:error, :expired_blob} = Service.call(s, request(s, "blob", fetch))
  end

  test "deep file references stay inside a projected line, including every name through paging",
       ctx do
    {_, r} = launch(ctx.phone)
    dirs = List.duplicate(String.duplicate("z", 180), 4)
    path = Path.join([ctx.project | dirs])
    File.mkdir_p!(path)
    names = for n <- 1..60, do: "record-#{n}-" <> String.duplicate("y", 160)
    for name <- names, do: File.write!(Path.join(path, name), "sample")

    folder =
      Enum.reduce(dirs, nil, fn name, parent ->
        attrs = %{"task_id" => r["task_id"]}
        attrs = if parent, do: Map.put(attrs, "directory_id", parent), else: attrs

        assert {:ok, %{"files" => rows}} =
                 Service.call(ctx.phone, request(ctx.phone, "files", attrs))

        Enum.find(rows, &(&1["name"] == name))["file_id"]
      end)

    {seen, nil} =
      Enum.reduce_while(1..10, {[], nil}, fn _, {seen, cursor} ->
        req = %{"task_id" => r["task_id"], "directory_id" => folder}
        req = if cursor, do: Map.put(req, "cursor", cursor), else: req

        assert {:ok, %{"files" => files, "next_cursor" => next} = page} =
                 Service.call(ctx.phone, request(ctx.phone, "files", req))

        assert length(files) == if(next, do: 50, else: 10)
        assert byte_size(Jason.encode!(page)) < Protocol.line_bytes()
        {if(next, do: :cont, else: :halt), {seen ++ Enum.map(files, & &1["name"]), next}}
      end)

    assert Enum.sort(seen) == Enum.sort(names)
  end

  test "an explicit unified diff covers the verified file and goes stale after a change", ctx do
    cwd = ctx.project
    git(cwd, ~w(init -q))
    path = Path.join(cwd, "code.txt")
    File.write!(path, "first\nbefore\n")
    git(cwd, ~w(add -- code.txt))

    git(cwd, [
      "-c",
      "user.name=Fixture",
      "-c",
      "user.email=test@example.invalid",
      "commit",
      "-qm",
      "initial"
    ])

    File.write!(path, "first\nafter\n")
    s = ctx.desktop
    task = stopped(ctx)
    attrs = %{"task_id" => task}
    assert {:ok, %{"files" => files}} = Service.call(s, request(s, "files", attrs))
    item = Enum.find(files, &(&1["name"] == "code.txt"))

    op =
      request(s, "preview", Map.merge(attrs, %{"view" => "diff", "file_id" => item["file_id"]}))

    assert {:ok, %{"blob_id" => id, "sha256" => digest, "mime" => "text/x-diff"}} =
             Service.call(s, op)

    fetch = Map.merge(attrs, %{"blob_id" => id, "sha256" => digest, "offset" => 0})
    assert {:ok, %{"data" => data, "done" => true}} = Service.call(s, request(s, "blob", fetch))
    patch = Base.decode64!(data)
    assert patch =~ "-before\n+after"
    refute patch =~ cwd
    File.write!(path, "first\nagain\nmore\n")
    assert {:error, :file_changed} = Service.call(s, op)
  end

  defp git(dir, args) do
    opts = [
      cwd: dir,
      env_mode: :replace,
      env: [{"HOME", dir}, {"GIT_CONFIG_NOSYSTEM", "1"}, {"PATH", "/usr/bin:/bin"}],
      timeout_ms: 10_000
    ]

    assert {:ok, %{exit: 0}} = CommandRunner.run(System.find_executable("git"), args, opts)
  end

  defp spec(ctx) do
    design = stopped(ctx)
    s = ctx.phone
    %{"revision" => rev, "project_id" => project} = detail(s, design)

    assert {:ok, %{"projects" => [%{"revision" => project_rev, "destinations" => [root]}]}} =
             Service.call(s, request(s, "projects"))

    text = "Build the selected revision only."
    path = Path.join(ctx.project, "proposal.md")
    File.write!(path, text)
    attrs = %{"task_id" => design}
    assert {:ok, %{"files" => files}} = Service.call(s, request(s, "files", attrs))
    file = Enum.find(files, &(&1["name"] == "proposal.md"))

    approve =
      request(
        s,
        "approve_spec",
        Map.merge(attrs, %{
          "expected_rev" => rev,
          "file_id" => file["file_id"],
          "folder_id" => root["folder_id"],
          "project_id" => project,
          "project_revision" => project_rev,
          "sha256" => Files.sha256(text)
        })
      )

    assert {:ok, %{"spec_id" => id, "spec_digest" => digest, "source_revision" => ^rev}} =
             Service.call(s, approve)

    build = %{
      "intent" => "build",
      "expected_rev" => 0,
      "folder_id" => root["folder_id"],
      "project_id" => project,
      "project_revision" => project_rev,
      "spec_id" => id,
      "spec_digest" => digest,
      "source_revision" => rev,
      "agent" => "claude",
      "text" => "Implement this."
    }

    {design, build, path}
  end

  @tag :own_worker
  test "an external spec can be read and approved in an authorized folder without a design session",
       ctx do
    s = ctx.phone
    {_turn, grant} = draft(s)
    assert {:ok, %{"project_id" => project, "folder_revision" => rev}} = Service.call(s, grant)
    attrs = %{"folder_id" => grant["folder_id"]}
    File.write!(Path.join(ctx.project, "external.md"), "External plan")

    assert {:ok, %{"files" => [%{"file_id" => file}]}} =
             Service.call(s, request(s, "spec_files", attrs))

    read = Map.merge(attrs, %{"file_id" => file, "offset" => 0})

    assert {:ok, %{"sha256" => sha, "data" => data, "done" => true}} =
             Service.call(s, request(s, "spec_read", read))

    assert Base.decode64!(data) == "External plan"

    attrs =
      Map.merge(attrs, %{
        "file_id" => file,
        "expected_rev" => rev,
        "project_id" => project,
        "project_revision" => 1,
        "sha256" => sha
      })

    assert {:ok, %{"spec_id" => _, "spec_digest" => ^sha}} =
             Service.call(s, request(s, "approve_spec", attrs))

    assert {:ok, %{"rows" => []}} = Service.call(s, request(s, "list"))
    assert %{status: :stopped} = WorkerManager.status(ctx.opts[:worker])
  end

  test "a new build uses the approved file only and never makes the checkout the conversation",
       ctx do
    {design, attrs, _} = spec(ctx)
    test = self()

    prepare = fn t, req, opts ->
      send(test, {:prepared, t.agent, t.native_id})
      CodingDriver.prepare(t, req, opts)
    end

    s = %{ctx.desktop | opts: Keyword.put(ctx.desktop.opts, :prepare, prepare)}
    op = request(s, "turn", attrs)
    assert {:ok, %{"task_id" => build, "project_id" => project} = receipt} = Service.call(s, op)
    assert project == attrs["project_id"] and build != design
    assert_receive {:prepared, "claude", nil}
    assert_receive {:coding_activity, _, ^build, :needs_input}, 15_000
    assert {:ok, ^receipt} = Service.call(s, op)

    assert %{"source_task" => ^design, "source_revision" => rev, "purpose" => "build"} =
             detail(s, build)

    assert rev == attrs["source_revision"]

    assert {:ok, %{"rows" => rows}} =
             Service.call(s, request(s, "list", %{"project_id" => project}))

    assert Enum.sort(Enum.map(rows, & &1["task_id"])) == Enum.sort([design, build])

    assert {:ok, _} =
             Service.call(
               s,
               request(s, "cancel", %{
                 "task_id" => build,
                 "turn_id" => receipt["turn_id"],
                 "expected_rev" => detail(s, build)["revision"]
               })
             )

    assert_receive {:coding_activity, _, ^build, :interrupted}, 15_000
    prompt = File.read!(Path.join(ctx.project, "build-input"))
    assert prompt =~ "Implement this."
    assert prompt =~ "Build the selected revision only."
    refute prompt =~ "confidential"
    refute prompt =~ "session-A"
  end

  test "a stale or tampered specification never starts a new billable turn", ctx do
    {_design, build, file} = spec(ctx)
    s = ctx.phone

    assert {:error, :stale_spec} =
             Service.call(s, request(s, "turn", %{build | "source_revision" => 99}))

    assert {:error, :stale_spec} =
             Service.call(
               s,
               request(s, "turn", %{build | "spec_digest" => String.duplicate("0", 64)})
             )

    File.write!(file, "Changed since approval")
    assert {:error, :stale_spec} = Service.call(s, request(s, "turn", build))
    assert File.read!(Path.join(ctx.project, "starts")) == "opened\n"
  end

  @tag :own_worker
  test "Stop addresses a single turn, holds its root until cleanup, closes the decision and releases its slot",
       ctx do
    s = ctx.phone
    {_, r} = launch(s)
    %{"revision" => rev} = detail(s, r["task_id"])

    stop =
      request(s, "cancel", %{
        "task_id" => r["task_id"],
        "turn_id" => r["turn_id"],
        "expected_rev" => rev
      })

    assert {:error, :wrong_turn} =
             Service.call(s, %{stop | "turn_id" => "old", "request_id" => "old"})

    assert {:ok, %{"status" => "stopping"}} = Service.call(s, stop)
    assert_receive {:coding_activity, _, _, :interrupted}, 15_000
    assert %{"last_result" => "stopped", "pending" => []} = detail(s, r["task_id"])
    assert {:ok, %{count: 0}} = MachineStore.operation(:restart_snapshot, server: ctx.store)
    assert %{active: 0} = WorkerManager.status(ctx.opts[:worker])
  end
end
