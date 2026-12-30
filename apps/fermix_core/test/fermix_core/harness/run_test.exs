defmodule FermixCore.Harness.RunTest do
  # async: false — each test spawns a real OS process group via the file's own
  # coding worker (never the global one) and drives a per-test Repo; the
  # `[fermix_core.harness]` app-env baseline is established here, not leaked.
  # All artifacts land under SafeRm tmp dirs; the vendor CLI is a generated stub.
  use ExUnit.Case, async: false

  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Harness.Adapters.ClaudeHeadless
  alias FermixCore.Harness.Adapters.CodexExec
  alias FermixCore.Harness.Ledger
  alias FermixCore.Harness.Run
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.FakeVendorCli

  @fixtures Path.expand("../../fixtures/harness", __DIR__)
  @codex_session "019f7d3f-3f21-7482-8c91-749fb4713417"
  @claude_session "19191a60-736f-4477-a4ac-0c0b3641cbcb"
  @report_fields ~w(reason exit_code usage result_text diagnostics_tail
                    framing_errors vendor_session_id artifact_truncated)a

  # The bound on what a run says and on its end: a real process group, under load.
  @arrival_ms 10_000

  # One worker for the file, as an engine has one. A test that breaks its
  # worker is tagged `:own_worker`, and gets its own.
  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    prior = Application.get_env(:fermix_core, :harness)
    Application.put_env(:fermix_core, :harness, max_active: 100)

    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-harness-run-#{unique}.db")
    repo = :"harness_run_repo_#{unique}"

    start_supervised!(
      {Repo,
       name: repo,
       enabled: true,
       coding_store: FermixTestSupport.CodingStore.start!(),
       database_path: db_path}
    )

    own? = Map.get(ctx, :own_worker, false)
    worker = if own?, do: start_supervised!({WorkerManager, name: nil}), else: ctx.worker
    workspace = FermixTestSupport.SafeRm.make_tmp_dir!("harness-run-workspace")
    stub_dir = FermixTestSupport.SafeRm.make_tmp_dir!("harness-run-stub")
    artifacts_base = FermixTestSupport.SafeRm.make_tmp_dir!("harness-run-artifacts")
    home = FermixTestSupport.SafeRm.make_tmp_dir!("harness-run-home")
    runs_root = Path.join(artifacts_base, "harness/runs")
    File.mkdir_p!(runs_root)

    on_exit(fn ->
      restore_harness(prior)

      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)

      Enum.each(
        [workspace, stub_dir, artifacts_base, home],
        &FermixTestSupport.SafeRm.rm_rf!/1
      )
    end)

    %{
      repo: repo,
      worker: worker,
      workspace: workspace,
      stub_dir: stub_dir,
      runs_root: runs_root,
      home: home
    }
  end

  describe "happy path" do
    test "codex fixture: completed with session id, usage, result artifact, spool", ctx do
      stub =
        FakeVendorCli.write!(ctx.stub_dir,
          lines: fixture_lines("codex_exec_success.jsonl"),
          result_text: "codex-final-answer"
        )

      {run_id, pid} = start_run(ctx, CodexExec, stub, %{})

      assert_receive {:harness_report_terminal, ^run_id, "completed", fields}, @arrival_ms
      refute_run_alive(pid)

      assert fields.vendor_session_id == @codex_session
      assert Map.has_key?(fields.usage, "input_tokens")
      assert fields.result_text == "codex-final-answer"
      assert fields.reason == nil
      assert fields.exit_code == 0
      assert fields.artifact_truncated == false

      spool = spool_path(ctx.runs_root, run_id)
      assert File.exists?(spool)
      assert File.read!(spool) =~ "thread.started"

      assert {:ok, row} = Ledger.get(run_id, server: ctx.repo)
      assert row.vendor_session_id == @codex_session
      assert %DateTime{} = row.started_at
      assert %DateTime{} = row.first_event_at
    end

    test "claude fixture: completed with session id, usage, result text, spool", ctx do
      stub =
        FakeVendorCli.write!(ctx.stub_dir, lines: fixture_lines("claude_stream_success.jsonl"))

      {run_id, pid} = start_run(ctx, ClaudeHeadless, stub, %{})

      assert_receive {:harness_report_terminal, ^run_id, "completed", fields}, @arrival_ms
      refute_run_alive(pid)

      assert fields.vendor_session_id == @claude_session
      assert Map.has_key?(fields.usage, "total_cost_usd")
      assert fields.result_text == "ok"
      assert fields.exit_code == 0

      spool = spool_path(ctx.runs_root, run_id)
      assert File.exists?(spool)
      assert File.read!(spool) =~ @claude_session

      # Claude has no vendor `-o` file, so the Run persists the stream-sourced
      # result to `result.txt` — the file the delivery/inline-await/get paths read.
      assert File.read!(result_path(ctx.runs_root, run_id)) == "ok"
    end
  end

  # env_test.exs proves `Harness.Env` ASSEMBLES the identity set; this proves `Run`
  # selects the right VALUES for it. Without a value assertion, a regression that
  # passes the wrong user — LOGNAME, a literal "unknown", state.home's basename —
  # spawns a perfectly healthy child that resolves the wrong keychain account and
  # dies with "Not logged in", which is exactly the 2026-07-26 bug and exactly what
  # every stub-CLI test is blind to.
  describe "child environment" do
    test "the spawned vendor receives the identity values Run resolved", ctx do
      dump = Path.join(ctx.runs_root, "child-env.txt")

      stub =
        FakeVendorCli.write!(ctx.stub_dir,
          lines: [~s({"type":"thread.started","thread_id":"t1"})],
          env_dump_path: dump
        )

      {run_id, pid} = start_run(ctx, CodexExec, stub, %{user: "child-env-op"})

      assert_receive {:harness_report_terminal, ^run_id, _status, _fields}, @arrival_ms
      refute_run_alive(pid)

      env = File.read!(dump)
      assert env =~ "USER=child-env-op"
      assert env =~ "HOME=#{ctx.home}"
      refute env =~ "FERMIX_TEST_SECRET"
    end

    # A hook the owner installed for the sessions they run by hand stays out of
    # a run that says who started it (`Harness.Env.mark/0`).
    test "a run of either vendor tells its CLI that Fermix started it", ctx do
      for {adapter, fixture} <- [
            {CodexExec, "codex_exec_success.jsonl"},
            {ClaudeHeadless, "claude_stream_success.jsonl"}
          ] do
        dump = Path.join(ctx.runs_root, "#{adapter.vendor()}-env.txt")

        stub =
          FakeVendorCli.write!(ctx.stub_dir, lines: fixture_lines(fixture), env_dump_path: dump)

        {run_id, pid} = start_run(ctx, adapter, stub, %{})
        assert_receive {:harness_report_terminal, ^run_id, "completed", _fields}, @arrival_ms
        refute_run_alive(pid)
        assert "FERMIX_STARTED_CLI=1" in String.split(File.read!(dump), "\n")
      end
    end
  end

  describe "failure classification" do
    # Regression (2026-07-26): claude reports an auth failure as a well-formed
    # `result` event with is_error, so `EventStream` counts it as an event and the
    # diagnostics tail stays empty — the ledger row carried only `exit_1`. The
    # vendor's text is the sole diagnosis, so a failed run must persist it to
    # `result.txt` for the durable delivery retry, which sees only the row —
    # and (2026-07-31) backfill the row's own diagnostics tail with the same
    # words, so surfaces that read only the ledger can explain the failure.
    #
    # The stream is Claude Code 2.1.353's own with no sign-in, as captured
    # (note `subtype: "success"` alongside `is_error: true` — the outcome
    # rides the exit code, not either field).
    #
    # M98 D10: the message before the result is tagged `authentication_failed`,
    # so the run's reason is `signed_out`; the words stay its result.
    test "a failed run persists the vendor's own error text as its result artifact", ctx do
      lines = fixture_lines("claude_2_1_353_not_logged_in.jsonl")
      stub = FakeVendorCli.write!(ctx.stub_dir, lines: lines, exit_code: 1)
      {run_id, pid} = start_run(ctx, ClaudeHeadless, stub, %{})

      assert_receive {:harness_report_terminal, ^run_id, "failed", fields}, @arrival_ms
      refute_run_alive(pid)

      assert fields.reason == "signed_out"
      assert fields.exit_code == 1
      assert fields.result_text == "Not logged in · Please run /login"
      assert fields.diagnostics_tail == ["Not logged in · Please run /login"]
      assert File.read!(result_path(ctx.runs_root, run_id)) =~ "Not logged in"
    end

    # A run's type comes from Claude Code's structured signals, never from its
    # words: a failed result that says it is not logged in, with no tag and no
    # status, keeps the reason its exit gave.
    test "a claude result's words never type the run", ctx do
      for words <- [
            "The login page read Not logged in, so I stopped before the form.",
            "Not logged in · Please run /login"
          ] do
        stub =
          FakeVendorCli.write!(ctx.stub_dir,
            lines: [
              ~s({"type":"system","subtype":"init","session_id":"#{@claude_session}"}),
              Jason.encode!(%{
                "type" => "result",
                "subtype" => "success",
                "is_error" => true,
                "result" => words
              })
            ],
            exit_code: 1
          )

        {run_id, pid} = start_run(ctx, ClaudeHeadless, stub, %{})

        assert_receive {:harness_report_terminal, ^run_id, "failed", fields}, @arrival_ms
        refute_run_alive(pid)

        assert fields.reason == "exit_1"
        assert fields.result_text == words
      end
    end

    # Claude Code 2.1.353 with a login it could not refresh, as captured: no
    # HTTP status, the message tagged `authentication_failed`.
    test "a claude run whose login expired is signed_out, with Claude Code's words", ctx do
      words = "Failed to authenticate: OAuth session expired and could not be refreshed"
      lines = fixture_lines("claude_2_1_353_login_expired.jsonl")
      stub = FakeVendorCli.write!(ctx.stub_dir, lines: lines, exit_code: 1)
      {run_id, pid} = start_run(ctx, ClaudeHeadless, stub, %{})

      assert_receive {:harness_report_terminal, ^run_id, "failed", fields}, @arrival_ms
      refute_run_alive(pid)

      assert fields.reason == "signed_out"
      assert fields.result_text == words
      assert hd(fields.diagnostics_tail) == words
    end

    # The same rule as a Code turn's (`FermixCoding.Claude.failure/1`): the
    # result's HTTP status first, then the tag of the latest message.
    test "a claude result's HTTP status Fermix has a word for, else its message's tag, is the run's reason",
         ctx do
      tagged = fn tag ->
        Jason.encode!(%{
          "type" => "assistant",
          "error" => tag,
          "message" => %{"content" => [%{"type" => "text", "text" => "Refused"}]}
        })
      end

      result = fn status ->
        Jason.encode!(%{
          "type" => "result",
          "subtype" => "success",
          "is_error" => true,
          "api_error_status" => status,
          "result" => "Refused"
        })
      end

      init = ~s({"type":"system","subtype":"init","session_id":"#{@claude_session}"})

      for {lines, reason} <- [
            {[init, result.(401)], "signed_out"},
            {[init, tagged.("authentication_failed"), result.(403)], "forbidden"},
            {[init, tagged.("rate_limit"), result.(nil)], "rate_limited"},
            {[init, tagged.("model_not_found"), result.(404)], "model_unavailable"},
            {[init, tagged.("server_error"), result.(500)], "provider_busy"},
            {[init, result.(500)], "exit_1"},
            {[init, tagged.("rate_limit"), tagged.(nil), result.(nil)], "exit_1"}
          ] do
        stub = FakeVendorCli.write!(ctx.stub_dir, lines: lines, exit_code: 1)
        {run_id, pid} = start_run(ctx, ClaudeHeadless, stub, %{})

        assert_receive {:harness_report_terminal, ^run_id, "failed", fields}, @arrival_ms
        refute_run_alive(pid)
        assert fields.reason == reason, inspect(lines)
        assert fields.result_text == "Refused"
      end
    end

    # 2026-11-03: Codex refused the model on `turn.failed` and wrote no `-o` result,
    # so the row carried `exit_1` beside Codex's stdin banner and the owner never
    # read why. Codex's own words become the failed run's result, as claude's do,
    # and lead the row's diagnostics.
    test "a codex turn.failed persists Codex's words as the failed run's result", ctx do
      message =
        "The 'lantern gray' model is not supported when using Codex with a ChatGPT account."

      stub =
        FakeVendorCli.write!(ctx.stub_dir,
          lines: [
            ~s({"type":"thread.started","thread_id":"t1"}),
            "Reading additional input from stdin...",
            ~s({"type":"turn.started"}),
            Jason.encode!(%{"type" => "turn.failed", "error" => %{"message" => message}})
          ],
          exit_code: 1
        )

      {run_id, pid} = start_run(ctx, CodexExec, stub, %{})

      assert_receive {:harness_report_terminal, ^run_id, "failed", fields}, 10_000
      refute_run_alive(pid)

      assert fields.reason == "exit_1"
      assert fields.result_text == message
      assert hd(fields.diagnostics_tail) == message
      assert File.read!(result_path(ctx.runs_root, run_id)) == message
    end

    # M98 D10: the streams codex-cli 0.166.0 printed with no sign-in and with
    # one it could not refresh (captured in a throwaway CODEX_HOME), through the
    # real stream and adapter: `signed_out`, with Codex's words kept as the result.
    test "a codex run that could not sign in is signed_out, with Codex's words", ctx do
      for {fixture, words} <- [
            {"codex_0_166_0_refresh_failed.jsonl",
             "Your access token could not be refreshed. Please log out and sign in again."},
            {"codex_0_166_0_not_signed_in.jsonl",
             "Missing bearer or basic authentication in header"}
          ] do
        stub = FakeVendorCli.write!(ctx.stub_dir, lines: fixture_lines(fixture), exit_code: 1)
        {run_id, pid} = start_run(ctx, CodexExec, stub, %{})

        assert_receive {:harness_report_terminal, ^run_id, "failed", fields}, @arrival_ms
        refute_run_alive(pid)

        assert fields.reason == "signed_out", fixture
        assert fields.exit_code == 1
        assert fields.result_text =~ words
        assert File.read!(result_path(ctx.runs_root, run_id)) =~ words
      end
    end

    test "a non-zero exit is failed/:exit_<code> regardless of events", ctx do
      stub =
        FakeVendorCli.write!(ctx.stub_dir,
          lines: [~s({"type":"thread.started","thread_id":"t1"}), ~s({"type":"turn.started"})],
          exit_code: 7
        )

      {run_id, pid} = start_run(ctx, CodexExec, stub, %{})

      assert_receive {:harness_report_terminal, ^run_id, "failed", fields}, @arrival_ms
      refute_run_alive(pid)
      assert fields.reason == "exit_7"
      assert fields.exit_code == 7
    end

    test "an oversized line breaches the framing budget → failed/:protocol", ctx do
      stub =
        FakeVendorCli.write!(ctx.stub_dir,
          lines: [String.duplicate("x", 200)],
          exit_code: 0
        )

      # max_event_bytes 64 + zero framing tolerance: the 200-byte line is a
      # framing violation on arrival, so push/2 returns {:error, {:protocol, …}}
      # and the run cancels itself and terminalizes failed/:protocol.
      {run_id, pid} =
        start_run(ctx, CodexExec, stub, %{max_event_bytes: 64, max_framing_errors: 0})

      assert_receive {:harness_report_terminal, ^run_id, "failed", fields}, @arrival_ms
      refute_run_alive(pid)
      assert fields.reason == "protocol"
      assert fields.framing_errors >= 1
    end
  end

  describe "stall watchdogs (advisory notices, run continues)" do
    test "the first-event watchdog fires the auth/config notice when nothing streams", ctx do
      stub =
        FakeVendorCli.write!(ctx.stub_dir,
          lines: [~s({"type":"thread.started","thread_id":"t1"})],
          hang_after: 0
        )

      {_run_id, pid} =
        start_run(ctx, CodexExec, stub, %{first_event_ms: 120, inactivity_ms: 30_000})

      assert_receive {:notice, text}, @arrival_ms
      assert text =~ "auth"
      assert text =~ "config"

      stop_run(pid)
    end

    test "the inactivity watchdog fires after events stop arriving", ctx do
      stub =
        FakeVendorCli.write!(ctx.stub_dir,
          lines: [
            ~s({"type":"thread.started","thread_id":"t1"}),
            ~s({"type":"turn.started"}),
            ~s({"type":"item.completed","item":{"id":"i","type":"agent_message","text":"hi"}})
          ],
          hang_after: 2
        )

      {_run_id, pid} =
        start_run(ctx, CodexExec, stub, %{first_event_ms: 30_000, inactivity_ms: 150})

      assert_receive {:notice, text}, @arrival_ms
      assert text =~ "activity"

      stop_run(pid)
    end
  end

  describe "wall clock" do
    test "the host timeout terminal maps to failed/:timeout via Timeouts.expired", ctx do
      attach_expired()

      stub =
        FakeVendorCli.write!(ctx.stub_dir,
          lines: [~s({"type":"thread.started","thread_id":"t1"})],
          hang_after: 0
        )

      {run_id, pid} =
        start_run(ctx, CodexExec, stub, %{
          wall_clock_ms: 300,
          first_event_ms: 30_000,
          inactivity_ms: 30_000
        })

      assert_receive {:harness_report_terminal, ^run_id, "failed", fields}, @arrival_ms
      refute_run_alive(pid)
      assert fields.reason == "timeout"

      assert_receive {:expired, %{ms: 300}, meta}, @arrival_ms
      assert meta.name == :harness_wall_clock
      assert meta.session_id == "harness_" <> run_id
    end
  end

  describe "cancellation" do
    test "cancel(:owner) mid-stream terminalizes cancelled", ctx do
      stub =
        FakeVendorCli.write!(ctx.stub_dir,
          lines: [
            ~s({"type":"thread.started","thread_id":"#{@codex_session}"}),
            ~s({"type":"turn.started"}),
            ~s({"type":"item.completed","item":{"id":"i","type":"agent_message","text":"hi"}})
          ],
          hang_after: 2
        )

      {run_id, pid} = start_run(ctx, CodexExec, stub, %{})

      # Proof the run is mid-stream: the first event's session id has been
      # persisted before we cancel.
      assert await_session_id(ctx.repo, run_id, pid) == @codex_session

      assert :ok = Run.cancel(pid, :owner)
      assert_receive {:harness_report_terminal, ^run_id, "cancelled", fields}, @arrival_ms
      refute_run_alive(pid)
      assert fields.reason == nil
    end
  end

  describe "worker loss" do
    @tag :own_worker
    test "a worker lost under a live manager ends the run as a lost manager does", ctx do
      stub =
        FakeVendorCli.write!(ctx.stub_dir,
          lines: [
            ~s({"type":"thread.started","thread_id":"#{@codex_session}"}),
            ~s({"type":"turn.started"})
          ],
          hang_after: 1
        )

      {run_id, pid} = start_run(ctx, CodexExec, stub, %{})
      assert await_session_id(ctx.repo, run_id, pid) == @codex_session

      %{port: port} = :sys.get_state(ctx.worker)
      send(ctx.worker, {port, {:data, "invalid envelope"}})

      assert_receive {:harness_report_terminal, ^run_id, "interrupted", fields}, @arrival_ms
      refute_run_alive(pid)
      assert fields.reason == "worker_lost"
    end
  end

  describe "artifact spool bound" do
    test "a huge stream truncates the spool but the run completes", ctx do
      middle =
        for n <- 1..40, do: ~s({"type":"item.completed","item":{"id":"i#{n}","type":"reasoning"}})

      lines =
        [~s({"type":"thread.started","thread_id":"#{@codex_session}"})] ++
          middle ++
          [~s({"type":"turn.completed","usage":{"input_tokens":1}})]

      # spool cap 100 bytes, host cap left large so the soft cap governs: spooling
      # stops, artifact_truncated is set, and the run runs on to its terminal event.
      {run_id, pid} =
        start_run(ctx, CodexExec, stub_from(ctx, lines), %{
          spool_limit_bytes: 100,
          max_output_bytes: 10_000_000
        })

      assert_receive {:harness_report_terminal, ^run_id, "completed", fields}, @arrival_ms
      refute_run_alive(pid)
      assert fields.artifact_truncated == true

      spool = spool_path(ctx.runs_root, run_id)
      assert File.exists?(spool)
      assert File.stat!(spool).size <= 300
    end
  end

  describe "progress telemetry" do
    test "emits [:fermix, :harness, :progress] with the run session id once throttle elapses",
         ctx do
      attach_progress()

      lines = [
        ~s({"type":"thread.started","thread_id":"#{@codex_session}"}),
        ~s({"type":"turn.started"}),
        ~s({"type":"item.completed","item":{"id":"i","type":"reasoning"}}),
        ~s({"type":"turn.completed","usage":{"input_tokens":1}})
      ]

      {run_id, pid} = start_run(ctx, CodexExec, stub_from(ctx, lines), %{progress_throttle_ms: 0})

      assert_receive {:harness_report_terminal, ^run_id, "completed", _fields}, @arrival_ms
      refute_run_alive(pid)

      assert_receive {:harness_progress, meta}, @arrival_ms
      assert meta.session_id == "harness_" <> run_id
    end
  end

  describe "report_terminal field completeness" do
    test "every terminal report carries the full field set", ctx do
      stub =
        FakeVendorCli.write!(ctx.stub_dir,
          lines: fixture_lines("codex_exec_success.jsonl"),
          result_text: "done"
        )

      {run_id, _pid} = start_run(ctx, CodexExec, stub, %{})

      assert_receive {:harness_report_terminal, ^run_id, "completed", fields}, @arrival_ms

      assert Enum.sort(Map.keys(fields)) == Enum.sort(@report_fields)
      assert is_binary(fields.vendor_session_id)
      assert is_map(fields.usage)
      assert is_binary(fields.result_text)
      assert is_list(fields.diagnostics_tail)
      assert is_integer(fields.framing_errors)
      assert is_integer(fields.exit_code)
      assert is_boolean(fields.artifact_truncated)
      assert fields.reason == nil
    end
  end

  # --- Helpers ------------------------------------------------------------

  defp start_run(ctx, adapter, stub_path, overrides) do
    plan = build_plan(adapter, stub_path, ctx.workspace)
    row = admit_row(ctx, adapter.vendor(), plan.cwd)
    # Captured in the closure so the Run's spawned notice process targets the
    # test process (a process-dictionary read there would see the wrong pid).
    test = self()

    args =
      Map.merge(
        %{
          row: row,
          plan: plan,
          prompt: "do the work",
          adapter: adapter,
          manager: test,
          repo: ctx.repo,
          runs_root: ctx.runs_root,
          home: ctx.home,
          # Seeded like `home` and for the same reason: `user/1` otherwise reads the
          # host's USER, and `Harness.Env` now requires it — a bare container or a
          # `User=`-less systemd unit would fail every run test on ambient state.
          user: "harness-op",
          worker: ctx.worker,
          wall_clock_ms: 30_000,
          first_event_ms: 5_000,
          inactivity_ms: 5_000,
          notice_fn: fn text -> send(test, {:notice, text}) end
        },
        overrides
      )

    {:ok, pid} = Run.start_link(args)
    {row.id, pid}
  end

  defp build_plan(adapter, stub_path, cwd) do
    ctx = %{
      cwd: cwd,
      sandbox_config: %{mode: :strict, workspace_root: cwd, allowed_roots: []},
      find_executable: fn _name -> stub_path end
    }

    {:ok, plan} = adapter.plan(%{}, ctx)
    plan
  end

  defp admit_row(ctx, vendor, cwd) do
    id = Ledger.generate_id()
    unique = System.unique_integer([:positive])

    attrs = %{
      id: id,
      vendor: vendor,
      rail: "local",
      status: "starting",
      cwd: cwd,
      worktree_root: cwd,
      lock_roots: ["#{cwd}-lock-#{unique}"],
      artifacts_dir: Path.join(ctx.runs_root, id),
      origin_kind: "chat",
      origin_session_id: "main-#{unique}",
      delivery_mode: "reply"
    }

    {:ok, row} = Ledger.admit(attrs, server: ctx.repo)
    row
  end

  defp stub_from(ctx, lines), do: FakeVendorCli.write!(ctx.stub_dir, lines: lines)

  defp fixture_lines(name) do
    @fixtures |> Path.join(name) |> File.read!() |> String.split("\n", trim: true)
  end

  defp spool_path(runs_root, run_id), do: Path.join([runs_root, run_id, "events.jsonl"])

  defp result_path(runs_root, run_id), do: Path.join([runs_root, run_id, "result.txt"])

  # The run says nothing when it has saved the vendor's session, so its state is
  # looked at now and after each thing it handles.
  defp await_session_id(repo, run_id, pid) do
    test = self()

    told = fn
      :waiting, {:noreply, %{vendor_session_id: sid}}, _run when is_binary(sid) ->
        send(test, {:session_saved, run_id})
        :done

      _waiting, _event, _run ->
        :waiting
    end

    :ok = :sys.install(pid, {told, :waiting}, @arrival_ms)

    if :sys.get_state(pid, @arrival_ms).vendor_session_id == nil,
      do: assert_receive({:session_saved, ^run_id}, @arrival_ms)

    {:ok, row} = Ledger.get(run_id, server: repo)
    row.vendor_session_id
  end

  defp refute_run_alive(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      @arrival_ms -> flunk("run #{inspect(pid)} did not stop within #{@arrival_ms} ms")
    end
  end

  defp stop_run(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal, @arrival_ms)
  catch
    :exit, _reason -> :ok
  end

  defp attach_expired do
    test_pid = self()
    handler = "harness-run-expired-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:fermix, :timeout, :expired],
      fn _event, measurements, meta, _ -> send(test_pid, {:expired, measurements, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp attach_progress do
    test_pid = self()
    handler = "harness-run-progress-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:fermix, :harness, :progress],
      fn _event, _measurements, meta, _ -> send(test_pid, {:harness_progress, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp restore_harness(nil), do: Application.delete_env(:fermix_core, :harness)
  defp restore_harness(value), do: Application.put_env(:fermix_core, :harness, value)
end
