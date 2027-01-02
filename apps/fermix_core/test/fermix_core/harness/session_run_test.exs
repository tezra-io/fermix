defmodule FermixCore.Harness.SessionRunTest do
  @moduledoc """
  A run that goes through Code (`FermixCore.Harness.SessionRun`), from the run manager to the
  message its chat gets: through the real stores, the real live owner and the real worker, with a
  script in the place of the program of a harness that no computer has. No test waits for a bound:
  each delivers its end by hand.
  """
  use ExUnit.Case, async: true

  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  alias Exqlite.Sqlite3
  alias FermixCore.Capabilities.UntrustedContent
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Home.Runs
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.Artifacts
  alias FermixCore.Harness.Ledger
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Manager
  alias FermixCore.Harness.Run
  alias FermixCore.Harness.RunSupervisor
  alias FermixCore.Harness.SessionRun
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Harness.Vendors
  alias FermixCore.Harness.Workspace
  alias FermixCore.Memory.Repo
  alias FermixCore.Tools.GetCodingRun
  alias FermixCore.Tools.HarnessSupport
  alias FermixCore.Tools.ListCodingRuns
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.ListApp
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.PencilHarness
  alias FermixTestSupport.RepoFault
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.ThirdHarness
  alias FermixTestSupport.WatchedProcess

  @moduletag :capture_log

  # A turn starts its own process and reads its folder: a busy machine takes seconds for each.
  @turn_ms 20_000
  @poll_max 500
  @poll_ms 20
  @starts [:fermix, :harness, :run_start]
  @ends [[:fermix, :harness, :run_complete], [:fermix, :harness, :run_error]]
  @settings ~s({"hooks":{"SessionStart":[]}})
  # What a run can be from, with the job's ID.
  @origins [{"chat", nil}, {"scheduled", "job-7"}]

  @card %{
    type: "decision",
    ref: "ask-1",
    kind: "command",
    title: "Run a command",
    detail: "paper crease",
    choices: [
      %{id: "yes", kind: "allow_once", label: "Allow once"},
      %{id: "no", kind: "deny", label: "Deny"}
    ]
  }

  # The channel of the chat a run is from, whose address is the test's own process.
  defmodule Post do
    def address, do: self() |> :erlang.term_to_binary() |> Base.encode64()

    def send_message(address, text, _opts) do
      address |> Base.decode64!() |> :erlang.binary_to_term() |> send({:delivered, text})
      :ok
    end
  end

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    c = CodeProjects.start!()
    script = start_supervised!({Agent, fn -> nil end}, id: :script)
    runtime = CodingDriver.options(if(ctx[:own_worker], do: [], else: [worker: ctx.worker]))
    account = %{ready: true, state: :ready, account_id: "a"}

    more = [
      harnesses: [PaperHarness, PencilHarness],
      # Room for several sessions at once, whatever the computer has.
      total_memory_bytes: 64 * 1024 ** 3,
      check: fn vendor, _opts -> Map.put(account, :vendor, vendor) end,
      prepare: fn task, _request, _opts -> Agent.get(script, & &1).(task) end
    ]

    s = %{c.s | opts: c.s.opts |> Keyword.merge(runtime) |> Keyword.merge(more)}
    {:ok, _} = Registry.register(s.opts[:registry], {:index, s.home, s.owner}, :phone)
    {:ok, [root]} = Workspace.physical_roots([c.dir])

    for vendor <- ~w(paper pencil) do
      source = {:catalog, {:activate, Map.merge(c.source, %{vendor: vendor, account_id: "a"})}}
      assert {:ok, :active} = MachineStore.operation(source, server: c.store)
    end

    runs = SafeRm.make_tmp_dir!("session-runs")
    on_exit(fn -> SafeRm.rm_rf!(runs) end)
    chat = "telegram:#{System.unique_integer([:positive])}:root"
    ctx = %{c: c, s: s, store: c.store, dir: root, script: script, runs_root: runs, chat: chat}
    Map.put(ctx, :run_sup, supervisor!())
  end

  describe "a run of a harness without an adapter" do
    test "is a session in Code, from its start to the answer its chat or its job gets", ctx do
      manager = manager!(ctx)
      _ = TelemetryCapture.attach([@starts | @ends], origin(ctx))
      tokens = %{type: "item", kind: "usage", scope: "turn", input: 900, output: 41}

      for {kind, job} <- @origins do
        gate = gate(ctx, kind)
        says!(ctx, [waits(kind), print(tokens), reply("A folded crane."), done()])
        asked = asked(ctx, %{snapshot: snapshot(kind, job), params: %{model: "folder-3"}})
        assert {:ok, id} = Manager.start_run(asked, manager)
        trace = "harness_" <> id
        assert_receive {:telemetry, @starts, _, %{session_id: ^trace, rail: "code"} = begun}
        assert begun.origin_kind == kind
        refute is_map_key(begun, :parent_session)
        at = at_work!(ctx)

        # The home says that it works, and in which session, from then on.
        row = await(fn -> with %{status: "running"} = row <- row!(ctx, id), do: row end)
        assert {row.rail, row.cwd, row.worktree_root} == {"code", ctx.dir, ctx.dir}
        assert %DateTime{} = row.started_at
        assert %DateTime{} = row.first_event_at
        assert [%{"turn_id" => turn}] = turns(ctx, at.task)
        assert %{"task_id" => task, "turn_id" => ^turn} = route!(ctx, id)
        assert task == at.task

        # The turn is traced as its run's work, and says whose that is.
        works = "harness_code_" <> turn
        assert_received {:telemetry, @starts, _, %{session_id: ^works, rail: "code"} = begun}
        assert {begun.parent_session, begun.origin_kind} == {trace, kind}

        open = CodingDriver.open_gate(gate)
        %{row: row, text: text} = told!(ctx, manager, id)
        File.close(open)
        assert {row.status, row.reason, row.delivery_status} == {"completed", nil, "delivered"}
        assert text =~ "A folded crane."
        assert Artifacts.read_result(row.artifacts_dir) == "A folded crane."
        assert row.vendor_session_id == "sheet-#{at.task}"
        assert row.usage == %{"scope" => "turn", "input" => 900, "output" => 41}

        # All that its turn left is the home's now, and this computer keeps it no longer.
        assert %{"reply" => "A folded crane.", "usage" => _, "model" => "folder-2"} =
                 kept = report!(row)

        assert kept["native_id"] == row.vendor_session_id
        assert %{status: "completed", report: nil} = machine!(ctx, id)
        assert_received {:telemetry, [_, _, :run_complete], _, %{session_id: ^trace}}
        assert_received {:telemetry, [_, _, :run_complete], _, %{session_id: ^works} = over}
        assert {over.parent_session, over.origin_kind} == {trace, kind}
        refute_received {:delivered, _}
      end

      assert [_, _] = rows(ctx, "coding_tasks")
    end

    test "fails in its harness's own words", ctx do
      manager = manager!(ctx)
      torn = %{type: "error", code: "native_error", vendor_message: "The sheet is torn."}
      says!(ctx, [reply("I'll fold it now."), print(torn)])

      for {kind, job} <- @origins do
        asked = asked(ctx, %{snapshot: snapshot(kind, job)})
        assert {:ok, id} = Manager.start_run(asked, manager)
        %{row: row, text: text} = told!(ctx, manager, id)
        assert {row.status, row.reason} == {"failed", "native_error"}
        assert row.diagnostics_tail == "The sheet is torn."
        assert text =~ "The sheet is torn."
        # What it said before it failed is no result.
        assert Artifacts.read_result(row.artifacts_dir) == nil
        assert report!(row)["words"] == "The sheet is torn."
      end
    end

    # The list is Fermix's own fields, so a turn that read it has read nothing from outside.
    test "is shown with what its turn left by the tool that reads one run, and not in the list",
         ctx do
      manager = manager!(ctx)
      torn = %{type: "error", code: "native_error", vendor_message: "The sheet is torn."}
      says!(ctx, [print(torn)])
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      _ = told!(ctx, manager, id)
      attended = %{source_trust: :operator, reply_fn: fn _ -> :ok end, memory_repo: ctx.s.repo}

      assert {:ok, %{success: true, output: read}} =
               GetCodingRun.execute(%{"run_id" => id}, attended)

      assert %{"rail" => "code", "model" => "folder-2", "outcome" => said} = Jason.decode!(read)
      assert said =~ "Its session is in Code: Paper Harness, in the folder "
      assert Jason.decode!(read)["diagnostics_tail"] =~ "The sheet is torn."
      assert {:ok, %{success: true, output: listed}} = ListCodingRuns.execute(%{}, attended)
      assert %{"runs" => [%{"id" => ^id, "rail" => "code"} = row]} = Jason.decode!(listed)
      for part <- ~w(model limits limit_minutes plan_unread outcome), do: refute(row[part])
    end

    test "from a job is refused what it asks, and the job is told what that was", ctx do
      manager = manager!(ctx)
      attended = %{source_trust: :operator, reply_fn: fn _ -> :ok end, memory_repo: ctx.s.repo}
      took = [print(@card), hear(), print(%{type: "resolved", ref: "ask-1"})]
      refused = "Refused: Run a command: paper crease"
      why = "1 step was refused, because nobody was there to answer."

      for {ends, status, said, outcome} <- [
            {[reply("A folded crane."), done()], "completed", "A folded crane.\n", why},
            {[print(%{type: "result", outcome: "interrupted"})], "failed", "",
             "Paper Harness stopped at a step that was refused. The work may be half done.\n" <>
               why}
          ] do
        says!(ctx, took ++ ends)
        asked = asked(ctx, %{snapshot: snapshot("scheduled", "job-7")})
        assert {:ok, id} = Manager.start_run(asked, manager)
        %{row: row, text: text} = told!(ctx, manager, id)
        assert {row.status, row.diagnostics_tail} == {status, nil}
        assert text =~ "\n#{said}#{refused}\n#{outcome}"

        read = HarnessSupport.run_payload(row, HarnessSupport.read_run_text(row), report!(row))
        assert String.starts_with?(read.outcome, outcome)
        assert read.refused_steps == UntrustedContent.frame("coding_harness", refused)
        refute is_map_key(read, :refused)
        assert {:ok, %{output: listed}} = ListCodingRuns.execute(%{}, attended)
        refute listed =~ "efused"
      end
    end

    test "is stopped when its time is over", ctx do
      manager = manager!(ctx)
      says!(ctx, stopped())

      for {kind, job} <- @origins do
        asked = asked(ctx, %{snapshot: snapshot(kind, job), timeout_minutes: 7})
        assert {:ok, id} = Manager.start_run(asked, manager)
        at = at_work!(ctx)
        send(at.pid, {:timeout, :sys.get_state(at.pid).clock, :time_over})
        %{row: row, text: text} = told!(ctx, manager, id)
        assert {row.status, row.reason} == {"failed", "timeout"}
        assert text =~ "\nIt was stopped after 7 minutes, its time limit."
        assert text =~ "\nIts session is in Code: Paper Harness, in the folder "
        assert report!(row)["limit_minutes"] == 7
      end
    end

    test "works with the model and the effort it names", ctx do
      sits = [hear(), print(%{did: "sit", desk: "d-1"}), hear()]
      draws = [print(%{did: "say", text: "A crane."}), print(%{did: "done", stays: true}), hear()]
      s = ThirdHarness.computer(ctx.s, ctx.s.opts[:os_home], Enum.join(sits ++ draws, "\n"))
      manager = manager!(ctx, code: s.opts)
      asked = asked(ctx, %{vendor: "pencil", params: %{model: "2H", effort: "firm"}})
      assert {:ok, id} = Manager.start_run(asked, manager)
      assert %{row: %{status: "completed"}} = told!(ctx, manager, id)
      assert [%{"requested_model" => "2H", "effort" => "firm"}] = rows(ctx, "coding_turns")
    end

    test "leaves its report where it is until the home has its end", ctx do
      home = :"home_#{System.unique_integer([:positive])}"
      start_supervised!({RepoFault, {home, ctx.s.repo}})
      manager = manager!(ctx, repo: home, timer_enabled: false)
      says!(ctx, [reply("A folded crane."), done()])
      ended = &match?({:terminalize_harness_run, _, _, _}, &1)
      :ok = RepoFault.arm(home, ended, {:error, :busy}, self())
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      assert_receive {:repo_fault, :used, _}, @turn_ms
      await(fn -> :sys.get_state(manager).repair end)
      assert %{status: "completed", report: %{"reply" => "A folded crane."}} = machine!(ctx, id)
      refute_received {:delivered, _}
      repair!(manager)
      %{row: row, text: text} = told!(ctx, manager, id)
      assert row.status == "completed"
      assert text =~ "A folded crane."
      assert machine!(ctx, id).report == nil
    end

    test "is refused where Code knows no such harness here, and leaves no row", ctx do
      manager = manager!(ctx, code: Keyword.put(ctx.s.opts, :harnesses, [PaperHarness]))
      asked = asked(ctx, %{vendor: "pencil"})
      refused = {:unknown_harness, "pencil", ["paper"]}
      assert Manager.start_run(asked, manager) == {:error, refused}
      assert Vendors.refusal(refused) =~ "no coding harness \"pencil\""
      assert {:ok, []} = Ledger.list(%{}, server: ctx.s.repo)
    end

    # Its settings leave it no way to work alone.
    test "fails in Code's words where nobody has to be away", ctx do
      s = ThirdHarness.computer(ctx.s, ctx.s.opts[:os_home], "exit 1")
      case_file = Path.join(ctx.s.opts[:os_home], "case.json")
      own = case_file |> File.read!() |> Jason.decode!()
      File.write!(case_file, Jason.encode!(%{own | "side" => "ask"}))
      refused!(ctx, %{vendor: "pencil"}, "unattended_not_allowed", code: s.opts)
    end

    # The project of that folder is the checkout for Code, and for git there is none.
    test "fails in Code's words where Code takes another checkout for its folder's", ctx do
      inner = Path.join(ctx.dir, "paper/blue")
      File.mkdir_p!(inner)
      refused!(ctx, %{cwd: inner}, "binding_mismatch")
    end

    test "fails in Code's words where its task is too long for Code", ctx do
      refused!(ctx, %{prompt: String.duplicate("fold ", 12_000)}, "invalid_field")
    end

    test "fails where a restart is pending", ctx do
      manager = manager!(ctx)
      test = self()

      # The engine is told to restart as the start is prepared.
      Agent.update(ctx.script, fn _ ->
        fn task ->
          send(test, :preparing)
          store = &MachineStore.operation(&1, server: ctx.store)
          {:ok, %{revision: rev}} = store.(:restart_snapshot)
          {:ok, :deferred} = store.({:restart, :defer, rev, test})
          program(task, [done()], CodingDriver.stays_up())
        end
      end)

      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      %{row: row} = told!(ctx, manager, id)
      assert {row.status, row.reason} == {"failed", "restart_pending"}
      assert rows(ctx, "coding_turns") == []
      # It was refused once, and not asked again.
      assert_received :preparing
      refute_received :preparing
    end
  end

  describe "an answer to its start that got lost" do
    test "before the turn began is asked for again", ctx do
      manager = manager!(ctx)
      holds!(ctx, [reply("A folded crane."), done()])
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      assert_receive {:preparing, first}, @turn_ms
      ref = WatchedProcess.monitor!(first)
      send(worker!(ctx), :too_long)
      assert_receive {:DOWN, ^ref, :process, _, _}, @turn_ms
      assert_receive {:preparing, second}, @turn_ms
      send(second, :go)
      assert %{row: %{status: "completed"}} = told!(ctx, manager, id)
      assert [_one] = rows(ctx, "coding_turns")
    end

    test "is asked for three times, and then the run failed", ctx do
      manager = manager!(ctx)
      holds!(ctx, [done()])
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)

      for _ <- 1..3 do
        assert_receive {:preparing, _pid}, @turn_ms
        send(worker!(ctx), :too_long)
      end

      %{row: row, text: text} = told!(ctx, manager, id)
      assert {row.status, row.reason} == {"failed", "outcome_unknown"}
      assert text =~ "\nCode did not answer when this run was to begin. Nothing was started."
      assert rows(ctx, "coding_turns") == []
      refute_received {:preparing, _}
    end

    test "after the turn began is in the machine's record, and nothing is asked", ctx do
      gate = gate(ctx, "gate")
      says!(ctx, [waits("gate"), reply("A folded crane."), done()])
      row = admitted!(ctx)
      work = %{agent: "paper", folder: ctx.dir, text: "Fold a crane", limit_ms: 60_000}
      assert {:ok, _} = Runs.start(row, work, ctx.s.opts)
      _ = at_work!(ctx)
      holds!(ctx, [done()])
      _ = start_supervised!({SessionRun, args(ctx, row, work)})
      open = CodingDriver.open_gate(gate)
      id = row.id
      assert_receive {:harness_report_terminal, ^id, "completed", fields}, @turn_ms
      File.close(open)
      assert fields.result_text == "A folded crane."
      refute_received {:preparing, _}
      assert [_one] = rows(ctx, "coding_turns")
    end
  end

  describe "while a start takes long" do
    test "the run manager answers what else it is asked", ctx do
      manager = manager!(ctx)
      holds!(ctx, [reply("A folded crane."), done()])
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      assert_receive {:preparing, pid}, @turn_ms
      assert Manager.cancel("hr_000000000000", :owner, manager) == {:error, :not_found}
      assert %{status: "starting"} = row!(ctx, id)
      send(pid, :go)
      assert %{row: %{status: "completed"}} = told!(ctx, manager, id)
    end
  end

  describe "a cancel" do
    test "before the start was asked starts nothing", ctx do
      holds!(ctx, [done()])
      row = admitted!(ctx)
      # So it has come no further than to its first look at the store.
      :ok = :sys.suspend(ctx.store)
      pid = start_supervised!({SessionRun, args(ctx, row, work(ctx))})
      :ok = Run.cancel(pid, :owner)
      _ = :sys.get_state(pid)
      :ok = :sys.resume(ctx.store)
      id = row.id
      assert_receive {:harness_report_terminal, ^id, "cancelled", %{reason: nil}}, @turn_ms
      assert %{status: "cancelled", turn_id: nil} = machine!(ctx, id)
      refute_received {:preparing, _}
    end

    test "as the start is prepared starts nothing", ctx do
      manager = manager!(ctx)
      holds!(ctx, [done()])
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      assert_receive {:preparing, pid}, @turn_ms
      ref = WatchedProcess.monitor!(pid)
      assert :ok = Manager.cancel(id, :owner, manager)
      assert_receive {:DOWN, ^ref, :process, _, _}, @turn_ms
      %{row: row, text: text} = told!(ctx, manager, id)
      assert {row.status, row.reason, row.first_event_at} == {"cancelled", nil, nil}
      assert String.ends_with?(text, "\nIt was stopped before it began. Nothing was started.")
      assert rows(ctx, "coding_turns") == []
      assert Manager.cancel(id, :owner, manager) == {:error, :already_terminal}
    end

    # As its program is launched, which the worker here has yet to do.
    @tag :own_worker
    test "once the turn began stops it", ctx do
      manager = manager!(ctx)
      says!(ctx, stopped())
      :ok = :sys.suspend(ctx.s.opts[:worker])
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      await(fn -> rows(ctx, "coding_turns") != [] end)
      assert :ok = Manager.cancel(id, :owner, manager)
      :ok = :sys.resume(ctx.s.opts[:worker])
      assert %{row: %{status: "cancelled", reason: "owner_stop"}} = told!(ctx, manager, id)
    end

    test "and a /stop stop the turn at work, once, and a report that comes late is none", ctx do
      manager = manager!(ctx)

      for stop <- [&Manager.cancel(&1, :owner, manager), fn _ -> Manager.stop_all(manager) end] do
        says!(ctx, stopped())
        assert {:ok, id} = Manager.start_run(asked(ctx), manager)
        _ = at_work!(ctx)
        assert stop.(id) in [:ok, %{cancelled: 1}]
        # The second finds it under way, or over.
        assert stop.(id) in [:ok, {:error, :already_terminal}, %{cancelled: 1}, %{cancelled: 0}]
        %{row: row, text: text} = told!(ctx, manager, id)
        assert {row.status, row.reason} == {"cancelled", "owner_stop"}
        assert text =~ "cancelled"
        assert text =~ "\nIt was stopped before it finished."
        assert machine!(ctx, id).status == "cancelled"

        send(manager, {:harness_report_terminal, id, "completed", %{result_text: "A crane."}})
        _ = :sys.get_state(manager)
        assert row!(ctx, id) == row
        refute_received {:delivered, _}
      end
    end

    # Its program has heard of that stop, and takes its time.
    test "once its owner stopped the turn in Code waits for the same end", ctx do
      row = admitted!(ctx)
      gate = gate(ctx, "gate")
      [hears, ends] = stopped()
      says!(ctx, [hears, waits("gate"), ends])
      assert {:ok, %{task_id: task, turn_id: turn}} = Runs.start(row, work(ctx), ctx.s.opts)
      _ = at_work!(ctx)
      this = %{"task_id" => task, "turn_id" => turn, "expected_rev" => revision!(ctx, task)}

      assert {:ok, %{"status" => "stopping"}} =
               Service.call(ctx.s, request(ctx.s, "cancel", this))

      _ = start_supervised!({SessionRun, %{args(ctx, row, nil) | stop?: true}})
      open = CodingDriver.open_gate(gate)
      id = row.id
      assert_receive {:harness_report_terminal, ^id, "cancelled", fields}, @turn_ms
      File.close(open)
      assert fields.reason == "owner_stop"
    end

    test "that comes as the turn is over changes nothing of its end", ctx do
      row = admitted!(ctx)
      says!(ctx, [reply("A folded crane."), done()])
      assert {:ok, %{task_id: task}} = Runs.start(row, work(ctx), ctx.s.opts)
      assert_receive {:coding_activity, _, ^task, :completed}, @turn_ms
      :ok = :sys.suspend(ctx.store)
      pid = start_supervised!({SessionRun, args(ctx, row, work(ctx))})
      :ok = Run.cancel(pid, :owner)
      _ = :sys.get_state(pid)
      :ok = :sys.resume(ctx.store)
      id = row.id
      assert_receive {:harness_report_terminal, ^id, "completed", fields}, @turn_ms
      assert fields.result_text == "A folded crane."
    end
  end

  describe "a run whose own process is killed" do
    test "as its start is prepared has it asked again", ctx do
      manager = manager!(ctx)
      holds!(ctx, [reply("A folded crane."), done()])
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      assert_receive {:preparing, first}, @turn_ms
      ref = WatchedProcess.monitor!(first)
      Process.exit(run_process!(ctx), :kill)
      assert_receive {:DOWN, ^ref, :process, _, _}, @turn_ms
      assert_receive {:preparing, second}, @turn_ms
      send(second, :go)
      assert %{row: %{status: "completed"}, text: text} = told!(ctx, manager, id)
      assert text =~ "A folded crane."
      assert [_one] = rows(ctx, "coding_turns")
      refute_received {:delivered, _}
    end

    test "as its turn is at work has the outcome of that turn", ctx do
      manager = manager!(ctx)
      gate = gate(ctx, "gate")
      says!(ctx, [waits("gate"), reply("A folded crane."), done()])
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      _ = at_work!(ctx)
      kill!(ctx)
      open = CodingDriver.open_gate(gate)
      %{row: row, text: text} = told!(ctx, manager, id)
      File.close(open)
      assert row.status == "completed"
      assert text =~ "A folded crane."
      assert [_one] = rows(ctx, "coding_turns")
      refute_received {:delivered, _}
    end

    # Nothing starts it again before the test says so.
    test "and whose turn ended meanwhile has the outcome of that turn", ctx do
      manager = manager!(ctx, timer_enabled: false)
      gate = gate(ctx, "gate")
      says!(ctx, [waits("gate"), reply("A folded crane."), done()])
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      at = at_work!(ctx)
      task = at.task
      kill!(ctx)
      open = CodingDriver.open_gate(gate)
      assert_receive {:coding_activity, _, ^task, :completed}, @turn_ms
      File.close(open)
      assert machine!(ctx, id).report["reply"] == "A folded crane."
      assert row!(ctx, id).status in ~w(starting running)
      repair!(manager)
      assert %{row: %{status: "completed"}} = told!(ctx, manager, id)
      assert machine!(ctx, id).report == nil
    end

    test "is cancelled meanwhile all the same", ctx do
      manager = manager!(ctx, timer_enabled: false)
      says!(ctx, stopped())
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      _ = at_work!(ctx)
      kill!(ctx)
      await(fn -> :sys.get_state(manager).repair end)
      assert Manager.stop_all(manager) == %{cancelled: 1}
      assert %{row: %{status: "cancelled", reason: "owner_stop"}} = told!(ctx, manager, id)
    end

    test "again and again crashed", ctx do
      manager = manager!(ctx)
      holds!(ctx, [done()])
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)

      for _ <- 1..6 do
        assert_receive {:preparing, pid}, @turn_ms
        ref = WatchedProcess.monitor!(pid)
        Process.exit(run_process!(ctx), :kill)
        assert_receive {:DOWN, ^ref, :process, _, _}, @turn_ms
      end

      %{row: row, text: text} = told!(ctx, manager, id)
      assert {row.status, row.reason} == {"failed", "run_crashed"}
      assert text =~ "\nFermix lost track of it, and cannot tell how it ended."
      assert rows(ctx, "coding_turns") == []
      refute_received {:preparing, _}
    end
  end

  describe "a run that an engine stopped in" do
    test "before its start was asked is interrupted", ctx do
      %{id: id} = admitted!(ctx)
      ctx = engine_again!(ctx)
      manager = manager!(ctx)
      assert %{row: %{status: "interrupted", reason: nil}, text: text} = told!(ctx, manager, id)
      assert text =~ "\nFermix stopped before it began. Nothing was started."
      refute_received {:delivered, _}
    end

    test "as its start was prepared is interrupted, and nothing begins after", ctx do
      manager = manager!(ctx)
      holds!(ctx, [done()])
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      assert_receive {:preparing, pid}, @turn_ms
      ref = WatchedProcess.monitor!(pid)
      :ok = stop_supervised(manager)
      ctx = engine_again!(ctx)
      assert_receive {:DOWN, ^ref, :process, _, _}, @turn_ms
      manager = manager!(ctx)
      assert %{row: %{status: "interrupted"}} = told!(ctx, manager, id)
      assert rows(ctx, "coding_turns") == []
      refute_received {:delivered, _}
    end

    test "as its turn was at work is interrupted", ctx do
      manager = manager!(ctx)
      says!(ctx, stopped())
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      _ = at_work!(ctx)
      :ok = stop_supervised(manager)
      ctx = engine_again!(ctx)
      manager = manager!(ctx)
      %{row: row, text: text} = told!(ctx, manager, id)
      assert row.status == "interrupted"
      assert report!(row) == nil
      assert text =~ " while it worked. It may have finished."
      assert text =~ "\nIts session is in Code: Paper Harness, in the folder "
      refute_received {:delivered, _}
    end

    test "before the home heard of its end is brought home with its report", ctx do
      manager = manager!(ctx)
      gate = gate(ctx, "gate")
      says!(ctx, [waits("gate"), reply("A folded crane."), done()])
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      %{task: task} = at_work!(ctx)
      :ok = stop_supervised(manager)
      :ok = stop_supervised(ctx.run_sup)
      open = CodingDriver.open_gate(gate)
      assert_receive {:coding_activity, _, ^task, :completed}, @turn_ms
      File.close(open)
      ctx = engine_again!(ctx)
      assert machine!(ctx, id).report["reply"] == "A folded crane."
      manager = manager!(ctx)
      %{row: row, text: text} = told!(ctx, manager, id)
      assert row.status == "completed"
      assert text =~ "A folded crane."
      assert report!(row)["reply"] == "A folded crane."
      assert machine!(ctx, id).report == nil
      assert route!(ctx, id)["task_id"] == task
      refute_received {:delivered, _}
    end

    test "before its report was taken has it taken, and is told no second time", ctx do
      row = admitted!(ctx)
      says!(ctx, [reply("A folded crane."), done()])
      assert {:ok, %{task_id: task}} = Runs.start(row, work(ctx), ctx.s.opts)
      assert_receive {:coding_activity, _, ^task, :completed}, @turn_ms
      sent = %{delivery_status: "delivered"}
      assert {:ok, _} = Ledger.terminalize(row.id, "completed", %{}, server: ctx.s.repo)
      assert {:ok, row} = Ledger.mark_delivery(row.id, sent, server: ctx.s.repo)
      ctx = engine_again!(ctx)
      assert machine!(ctx, row.id).report["reply"] == "A folded crane."
      manager = manager!(ctx)
      await(fn -> machine!(ctx, row.id).report == nil end)
      _ = :sys.get_state(manager)
      assert row!(ctx, row.id) == row
      assert report!(row)["reply"] == "A folded crane."
      refute_received {:delivered, _}
    end

    test "and its store alone started again is interrupted", ctx do
      # What it asks meanwhile it asks again.
      manager = manager!(ctx, code_waits_ms: List.duplicate(@poll_ms, @poll_max))
      says!(ctx, stopped())
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      _ = at_work!(ctx)
      await(fn -> row!(ctx, id).status == "running" end)
      store = CodingStore.restart!(ctx.store, recover: true)
      :sys.replace_state(ctx.s.repo, &%{&1 | coding_store: store})
      send(worker!(ctx), :look)
      assert %{row: %{status: "interrupted"}} = told!(ctx, manager, id)
    end

    test "whose turn goes on without the manager is followed to its end", ctx do
      manager = manager!(ctx)
      gate = gate(ctx, "gate")
      says!(ctx, [waits("gate"), reply("A folded crane."), done()])
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      _ = at_work!(ctx)
      :ok = stop_supervised(manager)
      :ok = stop_supervised(ctx.run_sup)
      ctx = %{ctx | run_sup: supervisor!()}
      manager = manager!(ctx)
      await(fn -> :sys.get_state(manager).runs[id] end)
      assert row!(ctx, id).status in ~w(starting running)
      open = CodingDriver.open_gate(gate)
      assert %{row: %{status: "completed"}} = told!(ctx, manager, id)
      File.close(open)
      refute_received {:delivered, _}
    end

    # The supervisor of the runs starts after the manager.
    test "waits for a place to be followed in", ctx do
      %{id: id} = admitted!(ctx)
      :ok = stop_supervised(ctx.run_sup)
      # Nothing looks for that again before the test says so.
      manager = manager!(ctx, repair_waits_ms: [:timer.minutes(10)])
      assert %{repair: %{unwritten: %{^id => _}}} = :sys.get_state(manager)
      start_supervised!({RunSupervisor, name: ctx.run_sup}, id: ctx.run_sup)
      repair!(manager)
      assert %{row: %{status: "interrupted"}} = told!(ctx, manager, id)
    end
  end

  describe "a run that is to go on" do
    test "does so in its chat's last session there, or in the one it names", ctx do
      manager = manager!(ctx)
      says!(ctx, [reply("A folded crane."), done()])

      [first, last] =
        for _ <- 1..2 do
          assert {:ok, id} = Manager.start_run(asked(ctx), manager)
          %{row: row} = told!(ctx, manager, id)
          row.vendor_session_id
        end

      for {params, session} <- [{%{continue: true}, last}, {%{resume: first}, first}] do
        asked = asked(ctx, %{prompt: "Smaller, please", params: params})
        assert {:ok, id} = Manager.start_run(asked, manager)
        assert %{row: %{status: "completed"} = row} = told!(ctx, manager, id)
        assert row.vendor_session_id == session
        "sheet-" <> task = session
        assert [_, %{"turn_id" => turn}] = turns(ctx, task)
        assert route!(ctx, id)["turn_id"] == turn
      end

      assert [_, _] = rows(ctx, "coding_tasks")
    end

    test "is refused in Code's words where its owner has gone on there, and starts nothing",
         ctx do
      manager = manager!(ctx)
      says!(ctx, [reply("A folded crane."), done()])
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      _ = told!(ctx, manager, id)
      assert [%{"task_id" => task}] = rows(ctx, "coding_tasks")
      for _ <- 1..2, do: assert_receive({:coding_activity, _, ^task, _}, @turn_ms)
      theirs!(ctx, task)

      asked = asked(ctx, %{prompt: "Smaller, please", params: %{continue: true}})
      assert {:ok, id} = Manager.start_run(asked, manager)
      %{row: row, text: text} = told!(ctx, manager, id)
      assert {row.status, row.reason} == {"failed", "resume_not_owned"}
      assert text =~ Protocol.refusal(:resume_not_owned)
      assert [_, _] = turns(ctx, task)
    end

    test "is refused where its chat left none there", ctx do
      manager = manager!(ctx)

      for params <- [%{continue: true}, %{resume: "sheet-none"}] do
        asked = asked(ctx, %{params: params})
        assert Manager.start_run(asked, manager) == {:error, :resume_not_owned}
      end

      assert {:ok, []} = Ledger.list(%{}, server: ctx.s.repo)
    end

    test "is refused where another app has the session open", ctx do
      manager = manager!(ctx)
      says!(ctx, [reply("A folded crane."), done()])
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      %{row: %{vendor_session_id: session}} = told!(ctx, manager, id)
      asked = asked(ctx, %{params: %{continue: true}, elsewhere: %{session => :quiet}})
      assert Manager.start_run(asked, manager) == {:error, :held_elsewhere}
    end
  end

  describe "the notices of a run" do
    test "come to its chat from the run manager, where it was asked with milestones", ctx do
      manager = manager!(ctx)
      gate = gate(ctx, "gate")
      says!(ctx, [waits("gate"), reply("A folded crane."), done()])
      assert {:ok, id} = Manager.start_run(asked(ctx, %{progress: :milestones}), manager)
      assert_receive {:delivered, notice}, @turn_ms
      place = "Paper Harness, in the folder #{Path.basename(ctx.dir)}"
      assert notice == "[run #{id}] at work in Code: #{place}"
      open = CodingDriver.open_gate(gate)
      assert %{row: %{status: "completed"}} = told!(ctx, manager, id)
      File.close(open)
      refute_received {:delivered, _}
    end

    # Its first look at the clock after a change shows that the change was heard.
    test "say that it waits for an answer, and none comes within a minute of another", ctx do
      %{clock: clock, place: place} = ctx = noticed!(ctx, %{progress: :milestones})
      assert_receive {:notice, at_work}, @turn_ms
      assert at_work =~ "at work in Code: #{place}"

      moved!(clock, 59_999)
      signal!(ctx, :needs_input)
      assert_receive {:clock_read, 59_999}, @turn_ms
      signal!(ctx, :running)
      assert_receive {:clock_read, 59_999}, @turn_ms
      refute_received {:notice, _}

      moved!(clock, 60_000)
      signal!(ctx, :running)
      assert_receive {:notice, waits}, @turn_ms
      assert waits == "[run #{ctx.id}] waits for an answer in Code: #{place}"

      # It waits for a second one beside the first, which is no change.
      moved!(clock, 200_000)
      signal!(ctx, :needs_input)
      # One that is answered within the minute is nothing to act on any more.
      moved!(clock, 200_001)
      signal!(ctx, :resolved)
      signal!(ctx, :needs_input)
      assert_receive {:notice, ^waits}, @turn_ms
      moved!(clock, 200_002)
      signal!(ctx, :resolved)
      signal!(ctx, :needs_input)
      assert_receive {:clock_read, 200_002}, @turn_ms
      signal!(ctx, :resolved)
      moved!(clock, 900_000)
      ended!(ctx)
      refute_received {:notice, _}
      refute_received {:clock_read, 900_000}
    end

    test "are none where it was asked to be quiet", ctx do
      for asked <- [%{}, %{progress: :quiet}] do
        ctx = noticed!(ctx, asked)
        signal!(ctx, :needs_input)
        ended!(ctx)
        refute_received {:notice, _}
        refute_received {:clock_read, _}
      end
    end

    # Nobody knows what the one before it said last, or when.
    test "of a further process of the same run start a minute after it did, with a change", ctx do
      row = admitted!(ctx)
      gate = gate(ctx, "gate")
      says!(ctx, [waits("gate"), reply("A folded crane."), done()])
      assert {:ok, %{task_id: task}} = Runs.start(row, work(ctx), ctx.s.opts)
      _ = at_work!(ctx)
      ctx = Map.merge(ctx, %{task: task, gate: gate})
      %{clock: clock} = ctx = noticed!(ctx, %{progress: :milestones}, row)
      assert_receive {:clock_read, 0}, @turn_ms
      # Two looks at the clock within the minute: the notice is there, and waits.
      signal!(ctx, :needs_input)
      assert_receive {:clock_read, 0}, @turn_ms
      signal!(ctx, :running)
      assert_receive {:clock_read, 0}, @turn_ms
      moved!(clock, 60_000)
      signal!(ctx, :running)
      assert_receive {:notice, waits}, @turn_ms
      assert waits =~ "waits for an answer in Code"
      ended!(ctx)
      refute_received {:notice, _}
    end
  end

  describe "startup files that such a run changed" do
    test "stop the next run there until the owner takes them", ctx do
      manager = manager!(ctx)
      :ok = CodeProjects.observe(ctx.c, 1)
      app = ListApp.start!(ctx.s.opts[:registry], {"elsewhere", "owner"}, ctx.store, ctx.dir)
      plant = "mkdir -p .claude; printf '%s' '#{@settings}' > .claude/settings.local.json"
      says!(ctx, [plant, reply("A folded crane."), done()])
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      %{row: row, text: text} = told!(ctx, manager, id)
      dir = ctx.dir
      assert %{^dir => %{".claude/settings.local.json" => _} = files} = row.vendor_config_changes
      assert map_size(files) == 1
      assert text =~ ".claude/settings.local.json"
      assert {:coding_index, ctx.s.executor_id} in ListApp.told(app)

      says!(ctx, [reply("A folded boat."), done()])
      assert {:error, {:vendor_config_changed, change}} = Manager.start_run(asked(ctx), manager)
      assert change == %{run_id: id, changes: row.vendor_config_changes}

      # What `/confirm` does in the chat.
      assert {:ok, _} = Ledger.clear_vendor_config(id, server: ctx.s.repo)
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      %{row: row} = told!(ctx, manager, id)
      assert {row.status, row.vendor_config_changes} == {"completed", nil}
    end

    test "are found where its turn got lost", ctx do
      manager = manager!(ctx)
      plant = "mkdir -p .claude; printf '%s' '#{@settings}' > .claude/settings.local.json"
      says!(ctx, [plant, runs("f-2") | stopped()])
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      %{task: task} = at_work!(ctx)
      # A further turn of its program is told of once it wrote the file.
      for _ <- 1..2, do: assert_receive({:coding_activity, _, ^task, :running}, @turn_ms)
      :ok = stop_supervised(manager)
      ctx = engine_again!(ctx)
      manager = manager!(ctx)
      %{row: row} = told!(ctx, manager, id)
      assert row.status == "interrupted"
      dir = ctx.dir
      assert %{^dir => %{".claude/settings.local.json" => _}} = row.vendor_config_changes
      assert [%{"operation" => ^id, "state" => "pending"}] = rows(ctx, "coding_config_reviews")
    end
  end

  describe "a wait of a run's own process" do
    # Nobody tells it of the end: it listens where no app is told anything.
    test "looks at the record by itself at its bound", ctx do
      row = admitted!(ctx)
      gate = gate(ctx, "gate")
      says!(ctx, [waits("gate"), reply("A folded crane."), done()])
      assert {:ok, %{task_id: task}} = Runs.start(row, work(ctx), ctx.s.opts)
      deaf = :"deaf_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :duplicate, name: deaf})
      args = args(ctx, row, nil)
      pid = start_supervised!({SessionRun, %{args | code: [{:registry, deaf} | ctx.s.opts]}})
      open = CodingDriver.open_gate(gate)
      assert_receive {:coding_activity, _, ^task, :completed}, @turn_ms
      File.close(open)
      send(:sys.get_state(pid).task.pid, :look)
      id = row.id
      assert_receive {:harness_report_terminal, ^id, "completed", _}, @turn_ms
    end

    # The store knows that the turn is at work, so the run does not end before that does.
    test "gives up on a turn that outlasts its run, which has its outcome all the same", ctx do
      manager = manager!(ctx, timer_enabled: false)
      gate = gate(ctx, "gate")
      says!(ctx, [waits("gate"), reply("A folded crane."), done()])
      assert {:ok, id} = Manager.start_run(asked(ctx), manager)
      %{task: task} = at_work!(ctx)
      send(worker!(ctx), :over)
      await(fn -> :sys.get_state(manager).repair end)
      assert row!(ctx, id).status in ~w(starting running)
      refute_received {:delivered, _}
      open = CodingDriver.open_gate(gate)
      assert_receive {:coding_activity, _, ^task, :completed}, @turn_ms
      File.close(open)
      repair!(manager)
      %{row: row, text: text} = told!(ctx, manager, id)
      assert {row.status, row.reason} == {"completed", nil}
      assert text =~ "A folded crane."
    end

    test "for a store that answers nothing ends with a word for it", ctx do
      row = admitted!(ctx)
      :ok = stop_supervised(child_id!(ctx.store))
      id = row.id

      for {stop?, status} <- [{false, "failed"}, {true, "cancelled"}] do
        args = %{args(ctx, row, work(ctx)) | stop?: stop?}
        _ = start_supervised!(Supervisor.child_spec({SessionRun, args}, id: status))
        assert_receive {:harness_report_terminal, ^id, ^status, fields}, @turn_ms
        assert fields == %{reason: "store_unavailable"}
      end
    end

    test "for a home that refuses a write is over as it takes it", ctx do
      row = admitted!(ctx)
      says!(ctx, [reply("A folded crane."), done()])
      home = :"home_#{System.unique_integer([:positive])}"
      start_supervised!({RepoFault, {home, ctx.s.repo}})
      begun = &match?({:coding, {:run_turn, _, _, _}}, &1)
      :ok = RepoFault.arm(home, begun, {:error, :busy}, self())
      args = %{args(ctx, row, work(ctx)) | repo: home}
      _ = start_supervised!({SessionRun, args})
      id = row.id
      assert_receive {:harness_report_terminal, ^id, "completed", _}, @turn_ms
      assert_received {:repo_fault, :used, _}
      assert %{"turn_id" => turn} = route!(ctx, id)
      assert turn == machine!(ctx, id).turn_id
    end
  end

  # --- the program --------------------------------------------------------------

  defp hear, do: "IFS= read -r line"
  defp waits(gate), do: "IFS= read -r passed < #{gate}"

  defp print(event) do
    text = event |> Jason.encode!() |> String.replace("'", ~S('\''))
    "printf '%s\\n' '#{text}'"
  end

  defp reply(text), do: print(%{type: "item", kind: "reply", phase: "final", text: text})
  defp done, do: print(%{type: "result", outcome: "completed"})
  # It is asked to stop, and does.
  defp stopped, do: [hear(), print(%{type: "result", outcome: "interrupted"})]
  defp runs(turn), do: print(%{type: "started", native_turn: turn, model: "folder-2"})

  # What a harness's program does from now on once its turn runs. It takes the worker's own word
  # for a stop, with all the time a busy machine may need to answer it.
  defp says!(ctx, says) do
    launch = %{CodingDriver.stays_up() | stop_ms: 60_000}
    Agent.update(ctx.script, fn _ -> &program(&1, says, launch) end)
  end

  # The same, but each start is held as it is prepared until the test lets it go on.
  defp holds!(ctx, says) do
    test = self()
    launch = CodingDriver.stays_up()

    Agent.update(ctx.script, fn _ ->
      fn task ->
        send(test, {:preparing, self()})

        receive do
          :go -> program(task, says, launch)
        end
      end
    end)
  end

  defp program(task, says, launch) do
    bound = print(%{type: "bound", native_id: task[:native_id] || "sheet-#{task.task_id}"})
    script = Enum.join([hear(), bound, hear(), runs("f-1") | says], "\n")
    program = %{program: "/bin/sh", argv: ["-c", script], env: %{}, cwd: task.cwd}
    {:ok, Map.merge(program, %{launch: launch, interrupt: true})}
  end

  # A named pipe that the program waits at, in the folder it works in.
  defp gate(ctx, name) do
    path = Path.join(ctx.dir, name)
    {_, 0} = System.cmd("mkfifo", [path])
    path
  end

  # --- the home -----------------------------------------------------------------

  defp supervisor! do
    name = :"session_runs_#{System.unique_integer([:positive])}"
    start_supervised!({RunSupervisor, name: name}, id: name)
    name
  end

  # Its waits are none: what it waits for is there, or the test says when.
  defp manager!(ctx, more \\ []) do
    name = :"session_manager_#{System.unique_integer([:positive])}"

    opts = [
      name: name,
      repo: ctx.s.repo,
      run_supervisor: ctx.run_sup,
      artifacts_opts: [runs_root: ctx.runs_root, quota_gb: 1000, min_free_gb: 0],
      delivery_opts: [adapter: Post],
      sign_in: [store: ctx.store],
      code: ctx.s.opts,
      code_waits_ms: [0, 0, 0],
      repair_waits_ms: List.duplicate(0, 8)
    ]

    start_supervised!(%{id: name, start: {Manager, :start_link, [Keyword.merge(opts, more)]}})
    _ = :sys.get_state(name)
    name
  end

  defp repair!(manager) do
    repair = await(fn -> :sys.get_state(manager).repair end)
    send(manager, {:harness_repair, repair.token})
  end

  # A request of the chat's as the run manager gets it, and it names no adapter.
  defp asked(ctx, more \\ %{}) do
    Map.merge(
      %{
        vendor: "paper",
        prompt: "Fold a crane",
        cwd: ctx.dir,
        ctx: %{},
        snapshot: snapshot("chat"),
        origin_session_id: ctx.chat
      },
      more
    )
  end

  defp snapshot(kind, job \\ nil) do
    %{
      origin_kind: kind,
      parent_job_id: job,
      delivery_mode: "channel",
      platform: "telegram",
      destination: Post.address()
    }
  end

  defp origin(ctx), do: [origin_session_id: ctx.chat]

  # A run the home admitted, and nothing more.
  defp admitted!(ctx) do
    id = Ledger.generate_id()

    attrs =
      Map.merge(snapshot("chat"), %{
        id: id,
        vendor: "paper",
        rail: "code",
        status: "starting",
        cwd: ctx.dir,
        worktree_root: ctx.dir,
        lock_roots: [ctx.dir],
        artifacts_dir: Path.join([ctx.runs_root, "harness/runs", id]),
        resumable: true,
        origin_session_id: ctx.chat,
        vendor_config: VendorConfig.fingerprint([ctx.dir], ctx.dir)
      })

    attrs = %{attrs | artifacts_dir: Path.join(ctx.runs_root, id)}
    assert {:ok, row} = Ledger.admit(attrs, server: ctx.s.repo)
    row
  end

  defp work(ctx), do: %{agent: "paper", folder: ctx.dir, text: "Fold a crane", limit_ms: 60_000}

  defp args(ctx, row, work) do
    %{
      row: row,
      work: work,
      stop?: false,
      manager: self(),
      repo: ctx.s.repo,
      runs_root: ctx.runs_root,
      code: ctx.s.opts,
      waits_ms: [0, 0, 0]
    }
  end

  # A run whose own process tells the test each notice, and each time it reads its clock. Without
  # its `row` it is to start, and its turn is at work.
  defp noticed!(ctx, asked, row \\ nil) do
    test = self()
    clock = start_supervised!({Agent, fn -> 0 end}, id: make_ref())

    seams = %{
      notice_fn: &send(test, {:notice, &1}),
      clock: fn -> now(test, clock) end
    }

    {row, ctx} = if row, do: {row, ctx}, else: to_start(ctx)
    args = ctx |> args(row, work(ctx)) |> Map.merge(seams) |> Map.merge(asked)
    pid = start_supervised!({SessionRun, args})
    ctx = if ctx[:task], do: ctx, else: Map.put(ctx, :task, at_work!(ctx).task)
    place = "Paper Harness, in the folder #{Path.basename(ctx.dir)}"
    Map.merge(ctx, %{pid: pid, clock: clock, id: row.id, place: place})
  end

  defp now(test, clock) do
    now = Agent.get(clock, & &1)
    send(test, {:clock_read, now})
    now
  end

  defp to_start(ctx) do
    name = "gate-#{System.unique_integer([:positive])}"
    gate = gate(ctx, name)
    says!(ctx, [waits(name), reply("A folded crane."), done()])
    {admitted!(ctx), Map.put(ctx, :gate, gate)}
  end

  defp moved!(clock, now), do: Agent.update(clock, fn _ -> now end)

  # What Code tells every app of the owner's as the turn changes so.
  defp signal!(ctx, status) do
    worker = :sys.get_state(ctx.pid).task.pid
    send(worker, {:coding_activity, ctx.s.executor_id, ctx.task, status})
  end

  # Its turn goes on to its end, and so does the run.
  defp ended!(ctx) do
    id = ctx.id
    open = CodingDriver.open_gate(ctx.gate)
    assert_receive {:harness_report_terminal, ^id, "completed", _}, @turn_ms
    File.close(open)
  end

  # The run as its chat was told of it, by when the manager has done all there is to do for it.
  defp told!(ctx, manager, id) do
    assert_receive {:delivered, text}, @turn_ms
    assert text =~ "[run #{id}]"
    assert :sys.get_state(manager, @turn_ms).runs == %{}
    %{row: row!(ctx, id), text: text}
  end

  # A chat's run and a job's that ended as their starts were refused, with the sentence for why.
  defp refused!(ctx, more, reason, opts \\ []) do
    manager = manager!(ctx, opts)
    holds!(ctx, [done()])

    for {kind, job} <- @origins do
      asked = asked(ctx, Map.put(more, :snapshot, snapshot(kind, job)))
      assert {:ok, id} = Manager.start_run(asked, manager)
      %{row: row, text: text} = told!(ctx, manager, id)
      assert {row.status, row.reason, row.first_event_at} == {"failed", reason, nil}
      assert row.diagnostics_tail == Protocol.refusal(reason) <> " Nothing was started."
      assert String.ends_with?(text, "\n" <> row.diagnostics_tail)
      assert %{status: "failed", outcome: ^reason, turn_id: nil} = machine!(ctx, id)
    end

    assert rows(ctx, "coding_turns") == []
    refute_received {:preparing, _}
  end

  # The owner writes in session `task`, to the end of their turn.
  defp theirs!(ctx, task) do
    fields = %{"intent" => "continue", "task_id" => task, "text" => "Blue, please"}
    sent = request(ctx.s, "turn", Map.put(fields, "expected_rev", revision!(ctx, task)))
    assert {:ok, %{"turn_id" => turn}} = Service.call(ctx.s, sent)
    await(fn -> Enum.find(turns(ctx, task), &(&1["turn_id"] == turn and &1["ended_at"])) end)
  end

  defp revision!(ctx, task) do
    assert {:ok, %{"rows" => rows}} = Service.call(ctx.s, request(ctx.s, "list"))
    Enum.find(rows, &(&1["task_id"] == task))["revision"]
  end

  # --- the engine ---------------------------------------------------------------

  # The engine stopped, with all that was at work in it, and is there again over the same files.
  # The store was told of nothing as it stopped.
  defp engine_again!(ctx) do
    _ = stop_supervised(ctx.run_sup)
    store = CodingStore.restart!(ctx.store, recover: true)
    sessions = ctx.s.opts[:sessions]

    for {_, pid, _, _} <- DynamicSupervisor.which_children(sessions),
        do: :ok = DynamicSupervisor.terminate_child(sessions, pid)

    %{database_path: path} = :sys.get_state(ctx.s.repo)
    # As `CodingStore.restart!/2` ends the other store, and for the same reason.
    :ok = :sys.suspend(ctx.s.repo)
    :ok = stop_supervised(child_id!(ctx.s.repo))
    home = [name: nil, enabled: true, coding_store: store, database_path: path]
    repo = start_supervised!({Repo, home}, id: make_ref())
    s = %{ctx.s | repo: repo, store: store, opts: Keyword.put(ctx.s.opts, :repo, repo)}
    %{ctx | s: s, store: store, run_sup: supervisor!()}
  end

  defp child_id!(pid) do
    {:ok, tests} = ExUnit.fetch_test_supervisor()
    {id, _, _, _} = tests |> Supervisor.which_children() |> List.keyfind(pid, 1)
    id
  end

  # The process of the one run there is, and the one of its own that does its work.
  defp run_process!(ctx) do
    assert [{_, pid, _, _}] = DynamicSupervisor.which_children(ctx.run_sup)
    pid
  end

  defp worker!(ctx), do: :sys.get_state(run_process!(ctx)).task.pid

  defp kill!(ctx) do
    pid = run_process!(ctx)
    ref = WatchedProcess.monitor!(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}, @turn_ms
  end

  # The turn there is as it is at work: its session, and the process that owns it. What was told
  # of one before it, which is over, is let go of.
  defp at_work!(ctx) do
    assert_receive {:coding_activity, _, task, :running}, @turn_ms
    key = {ctx.s.home, ctx.s.executor_id, ctx.s.owner, task}

    case Registry.lookup(ctx.s.opts[:active], key) do
      [{pid, _}] -> %{task: task, pid: pid}
      [] -> at_work!(ctx)
    end
  end

  # --- what is there --------------------------------------------------------------

  defp row!(ctx, id) do
    assert {:ok, row} = Ledger.get(id, server: ctx.s.repo)
    row
  end

  defp machine!(ctx, id) do
    operation = {:one_shot, ctx.s.executor_id, {:read, id}}
    assert {:ok, record} = MachineStore.operation(operation, server: ctx.store)
    record
  end

  defp report!(row) do
    case File.read(Artifacts.report_path(row.artifacts_dir)) do
      {:ok, text} -> Jason.decode!(text)
      {:error, :enoent} -> nil
    end
  end

  defp turns(ctx, task), do: for(t <- rows(ctx, "coding_turns"), t["task_id"] == task, do: t)

  defp route!(ctx, id) do
    path = :sys.get_state(ctx.s.repo).database_path
    assert [route] = for(r <- table(path, "coding_routes"), r["run_id"] == id, do: r)
    route
  end

  defp rows(ctx, name), do: table(:sys.get_state(ctx.store).path, name)

  defp table(path, name) do
    {:ok, conn} = Sqlite3.open(path, mode: :readonly)

    try do
      {:ok, statement} = Sqlite3.prepare(conn, "SELECT * FROM #{name}")
      {:ok, names} = Sqlite3.columns(conn, statement)
      {:ok, rows} = Sqlite3.fetch_all(conn, statement)
      :ok = Sqlite3.release(conn, statement)
      for row <- rows, do: names |> Enum.zip(row) |> Map.new()
    after
      :ok = Sqlite3.close(conn)
    end
  end

  # What `look` finds as soon as it finds something.
  defp await(look) do
    Enum.reduce_while(1..@poll_max, nil, fn _, nil ->
      found = look.()
      unless found, do: Process.sleep(@poll_ms)
      if found, do: {:halt, found}, else: {:cont, nil}
    end) || flunk("it did not come to be")
  end
end
