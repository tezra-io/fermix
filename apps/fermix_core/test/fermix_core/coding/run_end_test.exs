defmodule FermixCore.Coding.RunEndTest do
  @moduledoc """
  How the home's own run ends with its turn in Code: the time limit it brings, what it reports
  for the chat or the job it is from, and that Code has no word of its own for it. Through the
  real store, the real live owner and the real worker, with a script in the place of the program
  that speaks the worker's own events. No test waits for a limit: each delivers its end by hand,
  but for the one that has next to none.
  """
  use ExUnit.Case, async: true

  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.UsageCheck
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Home.Runs
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Run
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Harness.Workspace
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.TelemetryCapture

  @moduletag :capture_log

  # A turn starts its own process and reads its folder: a busy machine takes seconds for each.
  @turn_ms 20_000
  @limit_ms 30 * 60_000
  @now 1_804_000_000
  @opens 1_804_150_800
  @day %{minutes: 1_440, model: nil, used: 100, opens_at: @opens, mark: :used_up}
  @unmetered %{type: "result", outcome: "completed", unmetered: true}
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
  # Who started a run: the main chat, or a job.
  @chat %{origin_kind: "chat", origin_session_id: "main-1"}
  @job %{origin_kind: "scheduled", parent_job_id: "job-7"}
  @step %{"title" => "Run a command", "detail" => "paper crease"}

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    c = CodeProjects.start!()
    tasks = start_supervised!(Task.Supervisor)
    keeper = Supervisor.child_spec({UsageCheck, name: nil, now: fn -> @now end}, id: :keeper)
    runtime = CodingDriver.options(if(ctx[:own_worker], do: [], else: [worker: ctx.worker]))
    account = %{ready: true, state: :ready, billing: :subscription, account_id: "work"}

    more = [
      harnesses: [Harness.Codex, Harness.Claude, PaperHarness],
      # Room for several sessions at once, whatever the computer has.
      total_memory_bytes: 64 * 1024 ** 3,
      task_supervisor: tasks,
      check: fn vendor, _opts -> Map.put(account, :vendor, vendor) end,
      usage_check: start_supervised!(keeper),
      ask_usage: asked(self())
    ]

    s = %{c.s | opts: c.s.opts |> Keyword.merge(runtime) |> Keyword.merge(more)}
    {:ok, _} = Registry.register(s.opts[:registry], {:index, s.home, s.owner}, :phone)
    {:ok, [root]} = Workspace.physical_roots([c.dir])
    source = {:catalog, {:activate, Map.merge(c.source, %{vendor: "paper", account_id: "work"})}}
    assert {:ok, :active} = MachineStore.operation(source, server: c.store)
    %{s: s, store: c.store, dir: root}
  end

  describe "a run reports of its turn" do
    test "the last reply where it completed, and what is known of its session", ctx do
      tokens = %{type: "item", kind: "usage", scope: "turn", input: 900, output: 41}
      says = [reply("I'll fold it now."), print(tokens), reply("A folded crane."), done()]
      at = start!(ctx, "hr_pear", says)
      assert %{status: "completed", outcome: nil, report: report} = ended!(ctx, at, :completed)

      assert report == %{
               "reply" => "A folded crane.",
               "native_id" => "p.hr_pear",
               "model" => "folder-2",
               "usage" => %{"scope" => "turn", "input" => 900, "output" => 41}
             }
    end

    test "a long reply as far as any run's goes", ctx do
      long = String.duplicate("a", Run.result_text_max() + 500)
      at = start!(ctx, "hr_pear", [reply(long), done()])
      assert %{status: "completed", report: report} = ended!(ctx, at, :completed)
      assert report["reply"] == binary_part(long, 0, Run.result_text_max())
    end

    # The session in Code is as its program said: done.
    test "that it failed where its program was done and had given no reply", ctx do
      part = print(%{type: "item", kind: "reply", phase: "delta", text: "A fol"})

      for {id, says} <- [{"hr_pear", []}, {"hr_plum", [reply(" \n")]}, {"hr_fig", [part]}] do
        at = start!(ctx, id, says ++ [done()])
        ended = ended!(ctx, at, :completed)
        assert {^id, %{status: "failed", outcome: "incomplete_result"}} = {id, ended}
        refute is_map_key(ended.report, "reply")
        assert %{"status" => "completed", "failure" => nil} = turn!(ctx, at)
      end

      assert Protocol.failure_message("incomplete_result") =~ "closed without a final result"
    end

    test "the limits of a plan that is used up, and no reply", ctx do
      at = start!(ctx, "hr_pear", [reply("No paper is left."), print(@unmetered)])
      answer(asked!(), {:ok, [@day]})
      assert %{status: "failed", outcome: "quota", report: report} = ended!(ctx, at, :failed)
      day = %{"length" => "Day", "used" => 100, "mark" => "used_up", "opens_at" => @opens}
      assert report["limits"] == [day]
      refute is_map_key(report, "reply")
      refute is_map_key(report, "plan_unread")
    end

    test "that its plan could not be asked, beside an outcome that stands", ctx do
      unread = {:error, {"left", :unreadable_answer}}

      for {id, answer, marked} <- [{"hr_pear", unread, true}, {"hr_plum", {:ok, []}, nil}] do
        at = start!(ctx, id, [reply("A folded crane."), print(@unmetered)])
        answer(asked!(), answer)
        assert %{status: "completed", report: report} = ended!(ctx, at, :completed)
        assert {id, report["plan_unread"]} == {id, marked}
        assert report["reply"] == "A folded crane."
        refute is_map_key(report, "limits")
      end
    end

    test "its harness's own words where that failed, and no reply", ctx do
      torn = %{type: "error", code: "native_error", vendor_message: "The sheet is torn."}
      at = start!(ctx, "hr_pear", [reply("I'll fold it now."), print(torn)])
      assert %{status: "failed", outcome: "native_error"} = ended = ended!(ctx, at, :failed)
      assert ended.report["words"] == "The sheet is torn."
      assert %{"native_id" => "p.hr_pear", "model" => "folder-2"} = ended.report
      refute is_map_key(ended.report, "reply")
    end

    test "the minutes where its time limit passed, and no reply", ctx do
      at = held!(ctx, "hr_pear", [reply("I'll fold it and wait.")], stopped())
      _ = TelemetryCapture.attach([[:fermix, :timeout, :expired]], session_id: at.trace)
      pass!(at)
      assert %{status: "failed", outcome: "timeout"} = ended = ended!(ctx, at, :interrupted)
      assert ended.report["limit_minutes"] == 30
      assert %{"native_id" => "p.hr_pear", "model" => "folder-2"} = ended.report
      refute is_map_key(ended.report, "reply")
      assert %{"status" => "interrupted", "failure" => "timeout"} = turn!(ctx, at)
      assert_received {:telemetry, _, %{ms: @limit_ms}, %{name: :harness_wall_clock}}
    end

    test "no reply where it was stopped, by itself or by the owner", ctx do
      for {id, stop} <- [{"hr_pear", &stop/2}, {"hr_plum", &stop_in_code/2}] do
        at = held!(ctx, id, [reply("I'll fold it and wait.")], stopped())
        assert {:ok, _stopping} = stop.(ctx, at)
        ended = ended!(ctx, at, :interrupted)
        assert {^id, %{status: "cancelled", outcome: "owner_stop"}} = {id, ended}
        assert ended.report == %{"native_id" => "p." <> id, "model" => "folder-2"}
      end
    end

    test "no reply where access to Code was taken away", ctx do
      at = held!(ctx, "hr_pear", [reply("I'll fold it and wait.")], stopped())
      :ok = Live.revoke(ctx.s.opts[:registry], :all)
      assert %{status: "cancelled", outcome: word} = ended = ended!(ctx, at, :interrupted)
      assert word == "access_revoked"
      refute is_map_key(ended.report, "reply")
    end

    test "nothing where the engine stopped, or nobody knows how it ended", ctx do
      at = held!(ctx, "hr_pear", [reply("I'll fold it and wait.")], stopped())
      assert at.pid in Live.engine_stopping(ctx.s.opts[:registry])
      ended = ended!(ctx, at, :interrupted)
      assert %{status: "interrupted", outcome: "engine_stopped", report: none} = ended
      assert none == %{}

      at = start!(ctx, "hr_plum", [reply("I'll fold it now."), "exit 0"], unsure())
      ended = ended!(ctx, at, :unknown)
      assert %{status: "interrupted", outcome: "incomplete_result", report: none} = ended
      assert none == %{}
    end

    test "the same again until the home has taken it, and then its text is gone", ctx do
      at = start!(ctx, "hr_pear", [reply("A folded crane."), done()])
      ended = ended!(ctx, at, :completed)
      assert ended.report["reply"] == "A folded crane."
      assert read(ctx, at.run) == ended
      assert {:ok, :taken} = one_shot(ctx, {:report_taken, at.run.id})
      assert read(ctx, at.run) == %{ended | report: nil}
      assert [%{"report" => nil}] = rows(ctx, "coding_runs")
    end
  end

  describe "a run's time limit" do
    test "starts as its turn has a process, and ends it", ctx do
      at = start!(ctx, "hr_pear", [hear()], %{limit_ms: 1})
      assert %{status: "failed", outcome: "timeout"} = ended!(ctx, at, :interrupted)
    end

    # As the program is launched, which the worker here has yet to do.
    @tag :own_worker
    test "passes while its program starts", ctx do
      :ok = :sys.suspend(ctx.s.opts[:worker])
      at = start!(ctx, "hr_pear", [hear()])
      pass!(at)
      :ok = :sys.resume(ctx.s.opts[:worker])
      assert %{status: "failed", outcome: "timeout"} = ended!(ctx, at, :interrupted)
    end

    test "goes on while a question waits, which ends with it", ctx do
      at = start!(ctx, "hr_pear", [print(@card) | stopped()])
      task = at.task
      assert_receive {:coding_activity, _, ^task, :needs_input}, @turn_ms
      left = Process.read_timer(clock(at))
      assert is_integer(left) and left <= @limit_ms
      assert [%{"kind" => "request"}] = inbox(ctx)
      pass!(at)
      assert %{status: "failed", outcome: "timeout"} = ended!(ctx, at, :interrupted)
      assert inbox(ctx) == []
      assert [%{"state" => "expired"}] = rows(ctx, "coding_questions")
    end

    test "and a Stop are one outcome, which is that of the first", ctx do
      slow = [
        hear(),
        "IFS= read -r passed < gate",
        print(%{type: "result", outcome: "interrupted"})
      ]

      gate = gate(ctx)

      for {id, first, last, how} <- [
            {"hr_pear", &stop/2, &pass/2, {"cancelled", "owner_stop", nil}},
            {"hr_plum", &stop_in_code/2, &pass/2, {"cancelled", "owner_stop", nil}},
            {"hr_fig", &pass/2, &stop/2, {"failed", "timeout", 30}},
            {"hr_lime", &pass/2, &stop_in_code/2, {"failed", "timeout", 30}}
          ] do
        at = held!(ctx, id, [], slow)
        _ = TelemetryCapture.attach([[:fermix, :timeout, :expired]], session_id: at.trace)
        assert {:ok, _} = first.(ctx, at)
        # Its row says so at once, whoever stopped it.
        assert %{"status" => "stopping", "stopped" => 1} = turn!(ctx, at)
        refute match?({:error, why} when why != :stopping, last.(ctx, at))
        open = CodingDriver.open_gate(gate)
        ended = ended!(ctx, at, :interrupted)
        File.close(open)
        said = {ended.status, ended.outcome, ended.report["limit_minutes"]}
        assert {id, said} == {id, how}
        if how == {"failed", "timeout", 30}, do: assert_received({:telemetry, _, _, _})
        refute_received {:telemetry, _, _, _}
      end
    end

    # The plan is asked meanwhile, or the program was done as the Stop reached it.
    test "changes nothing of a turn that ended by itself", ctx do
      at = start!(ctx, "hr_pear", [reply("A folded crane."), print(@unmetered)])
      asker = asked!()
      _ = TelemetryCapture.attach([[:fermix, :timeout, :expired]], session_id: at.trace)
      pass!(at)
      answer(asker, {:ok, []})
      assert %{status: "completed", outcome: nil, report: report} = ended!(ctx, at, :completed)
      assert report["reply"] == "A folded crane."
      refute is_map_key(report, "limit_minutes")
      refute_received {:telemetry, _, _, _}

      last = [hear(), reply("A folded boat."), done()]
      at = held!(ctx, "hr_plum", [reply("I'll fold it and wait.")], last)
      pass!(at)
      assert %{status: "completed", outcome: nil, report: report} = ended!(ctx, at, :completed)
      assert report["reply"] == "A folded boat."
      refute is_map_key(report, "limit_minutes")
    end

    test "is no turn's of the owner's", ctx do
      at = sent!(ctx, %{"intent" => "start", "agent" => "paper"}, "p.own", [hear(), done()])
      task = at.task
      for _ <- 1..2, do: assert_receive({:coding_activity, _, ^task, :running}, @turn_ms)
      assert clock(at) == nil
      send(at.pid, {:timeout, make_ref(), :time_over})
      assert %{stopping: false, outcome: nil} = :sys.get_state(at.pid)
      assert {:ok, _} = stop_in_code(ctx, at)
      assert_receive {:coding_activity, _, ^task, _how}, @turn_ms
    end
  end

  describe "what a job's run asks" do
    test "gets its no as it is asked, and the run goes on to its reply", ctx do
      says = [print(@card), kept("told"), resolved(), reply("A folded crane."), done()]
      at = start!(ctx, "hr_pear", says, %{from: @job})
      assert %{status: "completed", outcome: nil, report: report} = ended!(ctx, at, :completed)
      assert report["reply"] == "A folded crane."
      step = Map.put(@step, "by", "nobody")
      assert report["refused"] == %{"nobody" => 1, "owner" => 0, "steps" => [step]}

      # It got one answer, which says that nobody gave it, and the record says for which run.
      said = %{"type" => "answer", "ref" => "ask-1", "choice" => "no", "answers" => %{}}
      assert told!(ctx, "told") == Map.put(said, "by", "nobody")
      assert [%{"state" => "resolved", "actor" => "job:job-7"}] = rows(ctx, "coding_questions")
      assert untold(ctx, at) == :ok
    end

    # A harness says of such a turn that it is done, or that it was stopped, which nobody asked.
    test "ends the run where its harness ends its turn at the no", ctx do
      for {id, how} <- [{"hr_pear", "completed"}, {"hr_plum", "interrupted"}] do
        ends = print(%{type: "result", outcome: how})
        says = [print(@card), hear(), resolved(), ends]
        at = start!(ctx, id, says, %{from: @job})
        ended = ended!(ctx, at, String.to_existing_atom(how))
        assert {^id, %{status: "failed", outcome: "incomplete_result"}} = {id, ended}
        assert %{"nobody" => 1, "steps" => [step]} = ended.report["refused"]
        assert Map.delete(step, "by") == @step
      end
    end

    # All that the harness has is a no that ends its turn.
    test "gets the no that the harness has", ctx do
      stop = %{id: "stop", kind: "cancel", label: "Deny and stop"}
      [yes, no] = @card.choices

      for {id, choices, given} <- [
            {"hr_pear", [yes, stop], "stop"},
            {"hr_plum", [stop, yes, no], "no"}
          ] do
        says = [print(%{@card | choices: choices}), kept("told"), resolved(), done()]
        at = start!(ctx, id, says, %{from: @job})
        assert %{status: "failed", report: report} = ended!(ctx, at, :completed)
        assert {id, told!(ctx, "told")["choice"]} == {id, given}
        assert report["refused"]["nobody"] == 1
      end
    end

    test "and is no permission stops the run, as its time limit does", ctx do
      submit = %{id: "yes", kind: "submit", label: "Answer"}
      field = %{id: "fold", label: "Which fold?", options: [], free_text: true}
      [yes, no] = @card.choices

      for {id, changed} <- [
            {"hr_pear", %{choices: [yes]}},
            {"hr_plum", %{fields: [field]}},
            {"hr_fig", %{kind: "question", choices: [submit, no]}},
            {"hr_lime", %{kind: "plan"}}
          ] do
        at = start!(ctx, id, [print(Map.merge(@card, changed)) | stopped()], %{from: @job})
        ended = ended!(ctx, at, :interrupted)
        assert {^id, %{status: "failed", outcome: "pending_decision"}} = {id, ended}
        refute is_map_key(ended.report, "refused")
        assert %{"status" => "interrupted", "failure" => "pending_decision"} = turn!(ctx, at)
        assert untold(ctx, at) == :ok
      end

      assert rows(ctx, "coding_questions") == []
    end

    test "has no answer that somebody passes on", ctx do
      gate = gate(ctx)
      says = ["IFS= read -r passed < #{gate}", reply("A folded crane."), done()]
      at = start!(ctx, "hr_pear", says, %{from: @job})
      refute Runs.attended?(at.run)
      assert Runs.attended?(Map.merge(at.run, @chat))
      assert Runs.requests(at.run, ctx.s.opts) == {:ok, []}
      asked = %{decision_id: "d", digest: "d"}
      assert pass_on(ctx, at, asked, :allow_once) == {:error, :not_for_a_run}
      open = CodingDriver.open_gate(gate)
      assert %{status: "completed"} = ended!(ctx, at, :completed)
      File.close(open)
    end

    # The report names the last of them, and how many there were.
    test "is kept as far as there is room for it", ctx do
      long = String.duplicate("crease ", 90)

      asks =
        for n <- 1..16 do
          card = %{@card | ref: "ask-#{n}", title: "Step #{n}", detail: "#{n}: " <> long}
          [print(card), hear(), resolved(card.ref)]
        end

      says = List.flatten(asks) ++ [reply("A folded crane."), done()]
      at = start!(ctx, "hr_pear", says, %{from: @job})
      assert %{status: "completed", report: report} = ended!(ctx, at, :completed)
      assert %{"nobody" => 16, "owner" => 0, "steps" => steps} = report["refused"]
      assert length(steps) in 10..15
      assert Enum.map(steps, & &1["title"]) == for(n <- (17 - length(steps))..16, do: "Step #{n}")
      assert for(step <- steps, do: byte_size(step["detail"])) |> Enum.uniq() == [400]
      assert byte_size(Jason.encode!(steps)) <= 6_144
    end

    # What a card says of an action it cannot show is for an app.
    test "is kept in its harness's words where its card was too large to show", ctx do
      long = String.duplicate("crease ", 5_000)
      says = [print(%{@card | detail: long}), hear(), resolved(), reply("A crane."), done()]
      at = start!(ctx, "hr_pear", says, %{from: @job})
      assert %{report: report} = ended!(ctx, at, :completed)
      assert %{"steps" => [%{"title" => "Run a command", "detail" => part}]} = report["refused"]
      assert part == binary_part(long, 0, 400)
    end
  end

  describe "what a chat's run asks" do
    test "waits for its owner, whose no is kept with the run and is their own", ctx do
      says = [print(@card), kept("told"), resolved(), reply("A folded crane."), done()]
      at = start!(ctx, "hr_pear", says)
      task = at.task
      assert_receive {:coding_activity, _, ^task, :needs_input}, @turn_ms
      assert {:ok, %{"accepted" => true}} = answer_in_code(ctx, at, "deny")
      assert %{status: "completed", report: report} = ended!(ctx, at, :completed)
      step = Map.put(@step, "by", "owner")
      assert report["refused"] == %{"nobody" => 0, "owner" => 1, "steps" => [step]}
      said = %{"type" => "answer", "ref" => "ask-1", "choice" => "no", "answers" => %{}}
      assert told!(ctx, "told") == said
    end

    test "and its owner allows is no refused step", ctx do
      says = [print(@card), hear(), resolved(), reply("A folded crane."), done()]
      at = start!(ctx, "hr_pear", says)
      task = at.task
      assert_receive {:coding_activity, _, ^task, :needs_input}, @turn_ms
      assert {:ok, %{"accepted" => true}} = answer_in_code(ctx, at, "allow_once")
      assert %{status: "completed", report: report} = ended!(ctx, at, :completed)
      refute is_map_key(report, "refused")
    end
  end

  describe "a chat's run" do
    test "passes its owner's answer on to what waits in its turn, once", ctx do
      for {id, answer, given, no} <- [
            {"hr_pear", :allow_once, "yes", 0},
            {"hr_plum", :deny, "no", 1}
          ] do
        says = [print(@card), kept(id), resolved(), reply("A folded crane."), done()]
        at = start!(ctx, id, says)
        asked = waits!(ctx, at)
        assert {asked.title, asked.detail} == {"Run a command", "paper crease"}
        assert Enum.map(asked.choices, & &1.kind) == ~w(allow_once deny)
        assert {:ok, %{accepted: true}} = pass_on(ctx, at, asked, answer)
        again = for answer <- [:allow_once, :deny], do: pass_on(ctx, at, asked, answer)
        assert Enum.all?(again, &(&1 in [{:error, :already_resolved}, {:error, :inactive}]))

        assert %{status: "completed", report: report} = ended!(ctx, at, :completed)
        said = %{"type" => "answer", "ref" => "ask-1", "choice" => given, "answers" => %{}}
        assert told!(ctx, id) == said
        assert get_in(report, ["refused", "owner"]) == if(no == 1, do: 1)
      end

      assert [_, _] = asked = rows(ctx, "coding_questions")
      assert Enum.all?(asked, &(&1["state"] == "resolved" and &1["actor"] =~ "chat:"))
    end

    test "and its owner in Code answer the same request once", ctx do
      says = [print(@card), kept("told"), resolved(), reply("A folded crane."), done()]
      at = start!(ctx, "hr_pear", says)
      asked = waits!(ctx, at)
      in_code = in_code(ctx, at, "deny")
      ways = [fn -> pass_on(ctx, at, asked, :deny) end, fn -> Service.call(ctx.s, in_code) end]
      answers = ways |> Enum.map(&Task.async/1) |> Task.await_many(@turn_ms)
      assert [_one] = for({:ok, _} = taken <- answers, do: taken)
      assert %{report: %{"refused" => %{"owner" => 1}}} = ended!(ctx, at, :completed)
      assert told!(ctx, "told")["choice"] == "no"
    end

    test "answers nothing but what waits in its own turn, and no more than yes or no", ctx do
      more = %{id: "always", kind: "allow_session", label: "Allow for this session"}
      card = %{@card | choices: [more | @card.choices]}
      says = [print(card), kept("told"), resolved(), reply("A folded crane."), done()]
      at = start!(ctx, "hr_pear", says)
      asked = waits!(ctx, at)
      assert Enum.map(asked.choices, & &1.kind) == ~w(allow_once deny)

      assert pass_on(ctx, at, %{asked | digest: "another"}, :allow_once) ==
               {:error, :changed_action}

      assert pass_on(ctx, at, %{asked | decision_id: "another"}, :allow_once) ==
               {:error, :already_resolved}

      other = %{at | run: Map.merge(at.run, %{id: "hr_fig", origin_session_id: "main-2"})}
      assert Runs.requests(other.run, ctx.s.opts) == {:error, :not_found}
      assert pass_on(ctx, other, asked, :allow_once) == {:error, :not_found}

      # What a run's scope could send by itself, past the one way in there is.
      [yes, _no] = Enum.map(asked.choices, & &1.id)
      sent = %{"task_id" => at.task, "turn_id" => at.turn, "digest" => asked.digest}
      sent = Map.merge(sent, %{"decision_id" => asked.decision_id, "choice_id" => yes})
      sent = Map.merge(sent, %{"expected_rev" => 1, "action_window" => "hr_pear"})
      always = Enum.find(card!(ctx, at)["choices"], &(&1["kind"] == "allow_session"))["id"]

      for wrong <- [
            %{"choice_id" => always},
            %{"reason" => "Fold it twice."},
            %{"answers" => [%{"field_id" => "f", "value" => "v"}]}
          ] do
        assert {wrong, by_hand(ctx, at, Map.merge(sent, wrong))} ==
                 {wrong, {:error, :not_for_a_run}}
      end

      assert by_hand(ctx, at, %{sent | "turn_id" => "another"}) == {:error, :wrong_turn}
      assert Runs.requests(at.run, ctx.s.opts) == {:ok, [asked]}
      assert {:ok, _} = pass_on(ctx, at, asked, :allow_once)
      assert %{status: "completed"} = ended!(ctx, at, :completed)
      assert told!(ctx, "told")["choice"] == "yes"
    end

    # The no that ends its harness's turn is one where the harness has no other.
    test "has no part in what its session asks in its owner's next turn", ctx do
      at = start!(ctx, "hr_pear", [reply("A folded crane."), done()])
      assert %{status: "completed"} = ended!(ctx, at, :completed)
      go_on = %{"intent" => "continue", "task_id" => at.task}
      says = [print(@card), kept("told"), resolved(), reply("A smaller crane."), done()]
      %{task: task} = own = sent!(ctx, go_on, "p.hr_pear", says)
      assert_receive {:coding_activity, _, ^task, :needs_input}, @turn_ms
      assert Runs.requests(at.run, ctx.s.opts) == {:error, :inactive}
      %{"decision_id" => id, "digest" => digest} = card!(ctx, own)
      theirs = %{decision_id: id, digest: digest}
      assert pass_on(ctx, at, theirs, :allow_once) == {:error, :inactive}
      assert {:ok, _} = answer_in_code(ctx, own, "deny")
      assert_receive {:coding_activity, _, ^task, :completed}, @turn_ms
      assert told!(ctx, "told")["choice"] == "no"
    end

    test "is given both answers only where its harness's request takes them", ctx do
      stop = %{id: "stop", kind: "cancel", label: "Deny and stop"}
      field = %{id: "fold", label: "Which fold?", options: [], free_text: true}
      [yes, no] = @card.choices
      long = String.duplicate("crease ", 5_000)

      for {id, changed, kinds} <- [
            {"hr_pear", %{choices: [yes, stop]}, ~w(allow_once cancel)},
            {"hr_plum", %{choices: [no]}, []},
            {"hr_fig", %{choices: [yes]}, []},
            {"hr_lime", %{choices: [yes, %{yes | id: "too"}, no]}, []},
            {"hr_date", %{fields: [field]}, []},
            {"hr_sloe", %{kind: "question"}, []},
            {"hr_kiwi", %{detail: long}, []}
          ] do
        at = start!(ctx, id, [print(Map.merge(@card, changed)) | stopped()])
        asked = waits!(ctx, at)
        assert {id, Enum.map(asked.choices, & &1.kind)} == {id, kinds}
        assert asked.title == "Run a command"
        # What a card says of an action it cannot show is for an app.
        assert asked.detail == if(id != "hr_kiwi", do: "paper crease")

        if kinds == [],
          do: assert(pass_on(ctx, at, asked, :deny) == {:error, :not_for_a_run})

        assert {:ok, _} = stop(ctx, at)
        assert Runs.requests(at.run, ctx.s.opts) == {:error, :inactive}
        assert pass_on(ctx, at, asked, :deny) == {:error, :inactive}
        assert %{status: "cancelled"} = ended!(ctx, at, :interrupted)
      end
    end
  end

  describe "Code itself" do
    test "tells its owner of no run's turn, and of their own next one as ever", ctx do
      torn = print(%{type: "error", code: "signed_out"})
      at = start!(ctx, "hr_pear", [torn])
      assert %{status: "failed", outcome: "signed_out"} = ended!(ctx, at, :failed)
      at = start!(ctx, "hr_plum", [reply("A folded crane."), done()])
      assert %{status: "completed"} = ended!(ctx, at, :completed)
      assert inbox(ctx) == []
      assert row!(ctx, at.task)["unread_count"] == 0
      assert rows(ctx, "coding_changes") == []

      go_on = %{"intent" => "continue", "task_id" => at.task}
      own = sent!(ctx, go_on, "p.hr_plum", [reply("A smaller crane."), done()])
      task = own.task
      assert_receive {:coding_activity, _, ^task, :completed}, @turn_ms
      assert [%{"task_id" => ^task, "status" => "completed", "unread" => 1} = told] = inbox(ctx)
      assert {told["kind"], told["turn_id"]} == {"result", own.turn}
      assert row!(ctx, task)["unread_count"] == 1
    end
  end

  # --- the program --------------------------------------------------------------

  defp hear, do: "IFS= read -r line"
  # It keeps the line in the file `name` of the folder it works in.
  defp kept(name), do: hear() <> "; printf '%s' \"$line\" > " <> name
  defp resolved(ref \\ "ask-1"), do: print(%{type: "resolved", ref: ref})

  defp print(event) do
    text = event |> Jason.encode!() |> String.replace("'", ~S('\''))
    "printf '%s\\n' '#{text}'"
  end

  defp reply(text), do: print(%{type: "item", kind: "reply", phase: "final", text: text})
  defp done, do: print(%{type: "result", outcome: "completed"})
  # It is asked to stop, and does.
  defp stopped, do: [hear(), print(%{type: "result", outcome: "interrupted"})]
  defp runs(turn), do: print(%{type: "started", native_turn: turn, model: "folder-2"})

  # The same computer, whose program does `says` once its turn runs. It takes the worker's own
  # word for a stop, with all the time a busy machine may need to answer it.
  defp speaking(ctx, native, says, launch) do
    bound = print(%{type: "bound", native_id: native})
    script = Enum.join([hear(), bound, hear(), runs("f-1") | says], "\n")

    prepare = fn task, _request, _opts ->
      program = %{program: "/bin/sh", argv: ["-c", script], env: %{}, cwd: task.cwd}
      {:ok, Map.merge(program, %{launch: launch, interrupt: true})}
    end

    %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, prepare)}
  end

  defp stays_up, do: %{CodingDriver.stays_up() | stop_ms: 60_000}
  # One whose work may go on elsewhere after it ended.
  defp unsure, do: %{launch: %{stays_up() | no_result: :unknown}}

  # A named pipe that the program waits at, in the folder it works in.
  defp gate(ctx) do
    path = Path.join(ctx.dir, "gate")
    {_, 0} = System.cmd("mkfifo", [path])
    path
  end

  # --- the plan -----------------------------------------------------------------

  # A question waits until the test answers it.
  defp asked(test) do
    fn vendor, _opts ->
      send(test, {:asked, vendor, self()})

      receive do
        {:answers, answer} -> answer
      end
    end
  end

  defp asked! do
    assert_receive {:asked, "paper", asker}, @turn_ms
    asker
  end

  defp answer(asker, answer), do: send(asker, {:answers, answer})

  # --- the run ------------------------------------------------------------------

  # A run of the main chat's, or of what it is `from`, as the home admits one and has it start a
  # session.
  defp start!(ctx, id, says, more \\ %{}) do
    {launch, more} = Map.pop(more, :launch, stays_up())
    {from, more} = Map.pop(more, :from, @chat)
    run = started(ctx, id, from)
    work = %{agent: "paper", folder: ctx.dir, text: "Fold a crane", limit_ms: @limit_ms}
    opts = speaking(ctx, "p." <> id, says, launch).opts
    assert {:ok, answer} = Runs.start(run, Map.merge(work, more), opts)
    at(ctx, answer.task_id, answer.turn_id, run)
  end

  defp at(ctx, task, turn, run) do
    %{run: run, task: task, turn: turn, pid: owner(ctx, task), trace: "harness_code_" <> turn}
  end

  # One whose turn has said all of `says`, and then does `next`. What is told of a further turn of
  # its program comes after all that.
  defp held!(ctx, id, says, next) do
    at = start!(ctx, id, says ++ [runs("f-2") | next])
    task = at.task
    for _ <- 1..3, do: assert_receive({:coding_activity, _, ^task, :running}, @turn_ms)
    at
  end

  defp started(ctx, id, from) do
    run = %{
      id: id,
      vendor: "paper",
      status: "starting",
      worktree_root: ctx.dir,
      lock_roots: [ctx.dir],
      vendor_config: VendorConfig.fingerprint([ctx.dir], ctx.dir)
    }

    run = Map.merge(run, from)
    claim = OneShot.claim(run, ctx.s.home, 4)
    assert {:ok, :reserved} = one_shot(ctx, {:start, run, claim})
    run
  end

  defp owner(ctx, task) do
    key = {ctx.s.home, ctx.s.executor_id, ctx.s.owner, task}

    case Registry.lookup(ctx.s.opts[:active], key) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  defp clock(at), do: :sys.get_state(at.pid).clock

  # The time of the run is over, as its clock says it. The live owner has heard so by then.
  defp pass!(at) do
    send(at.pid, {:timeout, clock(at), :time_over})
    _ = :sys.get_state(at.pid)
    :ok
  end

  defp pass(_ctx, at), do: {pass!(at), at}
  defp stop(ctx, at), do: Runs.stop(at.run, ctx.s.opts)

  defp stop_in_code(ctx, at) do
    asked = %{"task_id" => at.task, "turn_id" => at.turn}
    asked = Map.put(asked, "expected_rev", row!(ctx, at.task)["revision"])
    Service.call(ctx.s, request(ctx.s, "cancel", asked))
  end

  # The owner's answer in Code to the one card that waits, by the kind of its choice.
  defp answer_in_code(ctx, at, kind), do: Service.call(ctx.s, in_code(ctx, at, kind))

  defp in_code(ctx, at, kind) do
    open = request(ctx.s, "open", %{"task_id" => at.task})
    assert {:ok, %{"pending" => [card], "revision" => rev}} = Service.call(ctx.s, open)
    assert %{"id" => choice} = Enum.find(card["choices"], &(&1["kind"] == kind))
    asked = Map.take(card, ~w(task_id turn_id decision_id digest))
    request(ctx.s, "answer", Map.merge(asked, %{"choice_id" => choice, "expected_rev" => rev}))
  end

  # What the run finds waiting in its turn, as its owner is told that something does.
  defp waits!(ctx, at) do
    task = at.task
    assert_receive {:coding_activity, _, ^task, :needs_input}, @turn_ms
    assert {:ok, [asked]} = Runs.requests(at.run, ctx.s.opts)
    asked
  end

  defp pass_on(ctx, at, asked, answer) do
    given = asked |> Map.take([:decision_id, :digest]) |> Map.put(:answer, answer)
    Runs.answer(at.run, given, ctx.s.opts)
  end

  defp card!(ctx, at) do
    open = request(ctx.s, "open", %{"task_id" => at.task})
    assert {:ok, %{"pending" => [card]}} = Service.call(ctx.s, open)
    card
  end

  # A `coding_answer` in the run's own scope.
  defp by_hand(ctx, at, fields) do
    assert {:ok, scope} = Runs.scope(at.run, ctx.s.opts)
    Executor.call(scope, Map.put(fields, "type", "coding_answer"))
  end

  # What the program was told, as `kept/1` has it.
  defp told!(ctx, name), do: ctx.dir |> Path.join(name) |> File.read!() |> Jason.decode!()

  # No app heard that the run's session waits for an answer, or has anything of it to show.
  defp untold(ctx, at) do
    task = at.task
    refute_received {:coding_activity, _, ^task, :needs_input}
    assert inbox(ctx) == []
    assert rows(ctx, "coding_changes") == []
    :ok
  end

  # The end of the run as its turn ended so. Its session is closed by then: its place is free,
  # and its live owner goes, which the one of a session that stays loaded does not.
  defp ended!(ctx, at, how) do
    task = at.task
    assert_receive {:coding_activity, _, ^task, ^how}, @turn_ms
    assert places(ctx) == []
    if pid = owner(ctx, task), do: down!(pid)
    read(ctx, at.run)
  end

  defp down!(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, _, _}, @turn_ms
  end

  defp one_shot(ctx, op),
    do: MachineStore.operation({:one_shot, ctx.s.executor_id, op}, server: ctx.store)

  defp read(ctx, run) do
    assert {:ok, ended} = one_shot(ctx, {:read, run.id})
    ended
  end

  # --- what is there --------------------------------------------------------------

  defp turn!(ctx, at) do
    assert [turn] = for(t <- rows(ctx, "coding_turns"), t["turn_id"] == at.turn, do: t)
    turn
  end

  defp places(ctx), do: rows(ctx, "coding_reservations")

  defp rows(ctx, table) do
    {:ok, conn} = Sqlite3.open(:sys.get_state(ctx.store).path, mode: :readonly)

    try do
      {:ok, statement} = Sqlite3.prepare(conn, "SELECT * FROM #{table}")
      {:ok, names} = Sqlite3.columns(conn, statement)
      {:ok, rows} = Sqlite3.fetch_all(conn, statement)
      :ok = Sqlite3.release(conn, statement)
      for row <- rows, do: names |> Enum.zip(row) |> Map.new()
    after
      :ok = Sqlite3.close(conn)
    end
  end

  # --- the owner's app --------------------------------------------------------------

  # A Send of the owner's, whose program does `says` once its turn runs, in the session it has
  # under `native`.
  defp sent!(ctx, fields, native, says) do
    s = speaking(ctx, native, says, stays_up())
    row = if id = fields["task_id"], do: row!(ctx, id), else: %{}

    [folder] =
      for f <- rows(ctx, "coding_project_roots"), f["root"] == ctx.dir, do: f["folder_id"]

    fields = Map.merge(%{"text" => "Smaller, please"}, fields)
    fields = Map.put(fields, "expected_rev", row["revision"] || 0)
    fields = if id, do: fields, else: Map.put(fields, "folder_id", folder)
    assert {:ok, answer} = Service.call(s, request(s, "turn", fields))
    at(ctx, answer["task_id"], answer["turn_id"], nil)
  end

  defp row!(ctx, id) do
    assert {:ok, %{"rows" => rows}} = Service.call(ctx.s, request(ctx.s, "list"))
    assert %{} = Enum.find(rows, &(&1["task_id"] == id))
  end

  defp inbox(ctx) do
    assert {:ok, %{"entries" => entries}} = Service.call(ctx.s, request(ctx.s, "inbox"))
    entries
  end
end
