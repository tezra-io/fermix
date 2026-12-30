defmodule FermixCore.Jobs.SchedulerHealVerdictTest do
  # M106 §5.9 (stage S3, decision D8: the owner is told only when a fix did
  # not work), end to end through the Scheduler: a heal whose run decided to
  # rerun the job watches it. The next run settling ok closes it healed with
  # nothing sent; a failure concludes it once more, by the same claim, lease
  # and outbox and with no model, then closes it still failing, and a third
  # failure is kept quiet. The model is a scripted adapter and each job run a
  # runner the test settles; every time is injected.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog, only: [with_log: 1]

  alias FermixCore.Capabilities.Builtin
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Jobs.HealRun
  alias FermixCore.Jobs.Registry
  alias FermixCore.Jobs.Runner
  alias FermixCore.Jobs.RunnerSupervisor
  alias FermixCore.Jobs.Scheduler
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Memory.HistoryWriter
  alias FermixCore.Memory.Repo
  alias FermixCore.Tools.GetJobRun
  alias FermixCore.Tools.JobHealRespond
  alias FermixCore.Tools.ListJobRuns
  alias FermixTestSupport.RepoFault
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.TelemetryCapture

  @created ~U[2031-03-03 06:00:00.000000Z]
  @failed_at ~U[2031-03-04 07:10:00.000000Z]
  @now ~U[2031-03-04 07:30:00.000000Z]
  @heal_event [:fermix, :job, :heal]
  @note "The run stopped before it finished; one more run should tell whether it holds."

  defmodule ScriptedChannel do
    @moduledoc false

    def send_message(destination, text, _opts) do
      destination |> String.to_existing_atom() |> Agent.update(&(&1 ++ [text]))
    end
  end

  # One scripted model turn: the decision to rerun. Every chat is reported.
  # With a `:gate`, the loop first tells the gate who it is and waits for
  # `:go`, so a test can act while the heal run is mid-diagnosis.
  defmodule RerunProvider do
    @moduledoc false

    @behaviour FermixCore.Providers.Adapter

    @impl true
    def chat(_messages, _capabilities, opts) do
      send(Keyword.fetch!(opts, :test_pid), :provider_chat)
      opts |> Keyword.get(:gate) |> wait_at_gate()
      decision = Jason.encode!(%{"decision" => "rerun", "note" => Keyword.fetch!(opts, :note)})
      call = %{id: "fc_1", call_id: "call_1", name: "job_heal_respond", arguments: decision}
      {:ok, turn([call])}
    end

    @impl true
    def continue(_state, _tool_results, _opts), do: {:ok, turn([])}

    @impl true
    def to_provider_tools(capabilities), do: capabilities

    @impl true
    def parse_tool_calls(_response), do: []

    @impl true
    def parse_response(response), do: response

    @impl true
    def supports_streaming?, do: false

    defp wait_at_gate(nil), do: :ok

    defp wait_at_gate(gate) do
      send(gate, {:diagnosing, self()})

      receive do
        :go -> :ok
      end
    end

    defp turn(tool_calls) do
      %{
        content: "",
        tool_calls: tool_calls,
        usage: %{prompt_tokens: 1, completion_tokens: 1, total_tokens: 2},
        model: "mock",
        provider_state: %{}
      }
    end
  end

  # A runner that publishes its run id as the real one does, reports, and
  # settles its run as the test tells it, tracing the heal's move as the real
  # runner's settle does, then ends.
  defmodule SettlingRunner do
    @moduledoc false

    alias FermixCore.Jobs.Telemetry, as: JobTelemetry
    alias FermixCore.Memory.Repo

    def child_spec(opts) do
      %{
        id: {__MODULE__, Keyword.fetch!(opts, :run).id},
        start: {__MODULE__, :start_link, [opts]},
        restart: :temporary
      }
    end

    def start_link(opts) do
      run = Keyword.fetch!(opts, :run)
      repo = Keyword.fetch!(opts, :repo)
      notify = Keyword.fetch!(opts, :notify)
      parent = self()

      pid =
        spawn_link(fn ->
          :ok = Runner.put_run_id(run.id)
          send(parent, {:labelled, self()})
          send(notify, {:run_started, run, self()})

          receive do
            {:settle, attrs, settle_by} ->
              {:ok, {settled, job, settlement}} =
                Repo.settle_job_run(Map.merge(run, attrs), settle_by, server: repo)

              JobTelemetry.heal_settled(job, settled, settlement)
          end
        end)

      receive do
        {:labelled, ^pid} -> {:ok, pid}
      end
    end
  end

  # A store that takes the heal run's history write and never answers it, so
  # a test can end the run between its concluding write and its rerun's ask.
  defmodule HeldStore do
    @moduledoc false

    use GenServer

    def start_link({name, test_pid}), do: GenServer.start_link(__MODULE__, test_pid, name: name)

    @impl true
    def init(test_pid), do: {:ok, test_pid}

    @impl true
    def handle_call({:add_message, _key, _role, _content, _opts} = request, from, test_pid) do
      send(test_pid, {:history_write, from, request})
      {:noreply, test_pid}
    end
  end

  # A heal run that labels itself as the real one does, hands the test the
  # heal it was claimed with, and lives until the test ends it: the test makes
  # its writes, so it stands between its concluding write and its ask for as
  # long as the test needs.
  defmodule HeldHealRun do
    @moduledoc false

    def child_spec(opts) do
      %{
        id: {__MODULE__, Keyword.fetch!(opts, :heal).id},
        start: {__MODULE__, :start_link, [opts]},
        restart: :temporary
      }
    end

    def start_link(opts) do
      heal = Keyword.fetch!(opts, :heal)
      notify = Keyword.fetch!(opts, :notify)
      parent = self()

      pid =
        spawn_link(fn ->
          :ok = HealRun.put_heal_id(heal.id)
          send(parent, {:labelled, self()})
          send(notify, {:heal_run, :started, heal, self()})

          receive do
            :finish -> :ok
          end
        end)

      receive do
        {:labelled, ^pid} -> {:ok, pid}
      end
    end
  end

  setup do
    unique = System.unique_integer([:positive])
    dir = SafeRm.make_tmp_dir!("job-heal-verdict")
    repo = :"heal_verdict_repo_#{unique}"
    store = :"heal_verdict_store_#{unique}"
    tasks = :"heal_verdict_tasks_#{unique}"
    caps = :"heal_verdict_caps_#{unique}"
    runners = :"heal_verdict_runners_#{unique}"
    scheduler = :"heal_verdict_scheduler_#{unique}"
    channel = :"heal_verdict_channel_#{unique}"

    start_supervised!(
      {Repo, name: repo, enabled: true, database_path: Path.join(dir, "memory.db")}
    )

    writer = :"heal_verdict_writer_#{unique}"
    start_supervised!({HistoryWriter, name: writer, task_supervisor: tasks})

    start_supervised!({ConversationStore, name: store, repo: repo, writer: writer})

    start_supervised!({CapabilityRegistry, name: caps})

    for module <- [JobHealRespond, ListJobRuns, GetJobRun] do
      :ok = CapabilityRegistry.register(caps, Builtin.from_tool_module(module))
    end

    start_supervised!({RunnerSupervisor, name: runners})

    start_supervised!(%{
      id: channel,
      start: {Agent, :start_link, [fn -> [] end, [name: channel]]}
    })

    on_exit(fn -> SafeRm.rm_rf!(dir) end)

    scheduler_opts = [
      name: scheduler,
      repo: repo,
      runner_supervisor: runners,
      scheduler_enabled: true,
      timer_enabled: false,
      runner_module: SettlingRunner,
      heal_run_module: HealRun,
      runner_notify: self(),
      cues_running?: fn -> false end,
      clock: fn -> @now end,
      capability_registry: caps,
      adapter: RerunProvider,
      adapter_opts: [test_pid: self(), note: @note],
      delivery_adapter: ScriptedChannel,
      conversation_store: store,
      heal_inbox_opts: [
        jobs_config: [],
        configured_owners: %{"telegram" => Atom.to_string(channel)}
      ]
    ]

    start_supervised!({Scheduler, scheduler_opts}, id: :scheduler)

    %{
      repo: repo,
      scheduler: scheduler,
      scheduler_id: :scheduler,
      scheduler_opts: scheduler_opts,
      channel: channel
    }
  end

  # A heal run lives under the runner supervisor, so it outlives a Scheduler
  # that crashes or restarts alone; its rerun must reach the Scheduler running
  # then, by the name it is registered under, never the one that started it.
  test "a heal run that outlives a Scheduler restart starts its rerun through the new one", ctx do
    {_job, heal_id} = open_heal!(ctx)
    TelemetryCapture.attach([@heal_event], heal_id: heal_id)
    stop_supervised!(:scheduler)

    gated =
      Keyword.put(ctx.scheduler_opts, :adapter_opts, test_pid: self(), note: @note, gate: self())

    start_supervised!({Scheduler, gated}, id: :first_scheduler)

    assert :ok = Scheduler.tick(ctx.scheduler, now: @now)
    assert_receive {:diagnosing, loop}, 10_000

    stop_supervised!(:first_scheduler)
    start_supervised!({Scheduler, gated}, id: :second_scheduler)
    send(loop, :go)

    assert_receive {:run_started, %{trigger: "manual"}, _runner}, 10_000

    assert_receive {:telemetry, @heal_event, _m, %{phase: "rerun", rerun_outcome: "started"}},
                   10_000

    assert {:ok, %{state: "watching", rerun_outcome: "started"}} = get_heal(ctx, heal_id)
    assert [message] = sent(ctx)
    assert message =~ "Fermix has asked for it to run again now."
  end

  test "a clean run after the rerun closes the heal healed, and nothing more is sent", ctx do
    {_job, heal_id} = open_heal!(ctx)
    TelemetryCapture.attach([@heal_event], heal_id: heal_id)

    assert :ok = Scheduler.tick(ctx.scheduler, now: @now)
    assert_receive :provider_chat, 10_000
    assert_receive {:run_started, %{trigger: "manual"} = rerun, runner}, 10_000

    assert {:ok, %{state: "watching", rerun_at: %DateTime{}}} = get_heal(ctx, heal_id)
    assert {:ok, %{trigger: "manual"}} = Repo.get_job_run(rerun.id, server: ctx.repo)
    send(runner, {:settle, ok_attrs(1), :ok})

    assert_receive {:telemetry, @heal_event, _m, %{phase: "closed", outcome: "healed"}}, 10_000
    assert {:ok, %{state: "closed", outcome: "healed"}} = get_heal(ctx, heal_id)
    assert {:ok, []} = Repo.job_heals_call(:open_heals, server: ctx.repo)
    assert [_one_message] = sent(ctx)
  end

  test "a failure after the rerun sends one more message, with no model, and closes it", ctx do
    {job, heal_id} = open_heal!(ctx)
    TelemetryCapture.attach([@heal_event], heal_id: heal_id)

    assert :ok = Scheduler.tick(ctx.scheduler, now: @now)
    assert_receive :provider_chat, 10_000
    assert_receive {:run_started, _rerun, runner}, 10_000

    send(runner, {:settle, failed_attrs(1, "crashed"), {:failed, :other}})

    assert_receive {:telemetry, @heal_event, _m, %{phase: "verdict"}}, 10_000

    assert_receive {:telemetry, @heal_event, _m, %{phase: "closed", outcome: "still_failing"}},
                   10_000

    refute_received :provider_chat
    assert [first, second] = sent(ctx)
    assert first =~ @note
    assert second =~ "is still failing after Fermix asked for it to run again"
    refute second =~ @note

    # A third failure of the same kind is kept quiet: nothing opens, nothing goes.
    TelemetryCapture.attach([@heal_event], job_id: job.id)
    assert {:ok, _run} = Scheduler.run_now(ctx.scheduler, job.id, now: DateTime.add(@now, 120))
    assert_receive {:run_started, _third, third_runner}, 10_000
    ref = Process.monitor(third_runner)
    send(third_runner, {:settle, failed_attrs(3, "crashed"), {:failed, :other}})
    assert_receive {:DOWN, ^ref, :process, ^third_runner, _reason}, 10_000

    for phase <- ["opened", "joined", "verdict"] do
      refute_received {:telemetry, @heal_event, _m, %{phase: ^phase}}
    end

    assert {:ok, []} = Repo.job_heals_call(:open_heals, server: ctx.repo)
    assert [_first, _second] = sent(ctx)

    assert {:ok, %{state: "closed", outcome: "still_failing", run_count: 2}} =
             get_heal(ctx, heal_id)
  end

  # HEAL-1: the heal run concludes first (watching, `rerun_at` stamped, the
  # lease let go) and asks second, so a run that ends between them, or before
  # what came of its ask is recorded, leaves a heal watching for a rerun
  # nothing asked for. The Scheduler asks for it from the record, once, and
  # leaves alone the heal of a heal run that still lives.
  describe "a concluded rerun whose heal run ended before what came of its ask was recorded" do
    test "a heal run killed after its concluding write and before its ask: the Scheduler asks",
         ctx do
      {job, heal_id} = open_heal!(ctx)
      TelemetryCapture.attach([@heal_event], heal_id: heal_id)
      held = start_held_store!()
      ctx = restart_scheduler!(ctx, conversation_store: held)

      assert :ok = Scheduler.tick(ctx.scheduler, now: @now)
      assert_receive {:history_write, {heal_run, _tag}, _request}, 10_000

      assert {:ok, %{state: "watching", rerun_at: %DateTime{}, rerun_outcome: nil}} =
               get_heal(ctx, heal_id)

      ref = Process.monitor(heal_run)
      Process.exit(heal_run, :kill)
      assert_receive {:DOWN, ^ref, :process, ^heal_run, :killed}

      job_id = job.id

      assert_receive {:run_started, %{trigger: "manual", job_id: ^job_id} = rerun, _runner},
                     10_000

      rerun_id = rerun.id

      assert_receive {:telemetry, @heal_event, _m,
                      %{phase: "rerun", rerun_outcome: "started", run_id: ^rerun_id}},
                     10_000

      assert {:ok, %{state: "watching", rerun_outcome: "started"}} = get_heal(ctx, heal_id)
      assert [_message] = sent(ctx)
    end

    # The Scheduler counts a heal run's abnormal end under the lease that run
    # held; a run that already concluded let it go, so nothing is counted.
    test "a heal run killed after its concluding write counts no attempt", ctx do
      {_job, heal_id} = open_heal!(ctx)
      TelemetryCapture.attach([@heal_event], heal_id: heal_id)
      held = start_held_store!()
      ctx = restart_scheduler!(ctx, conversation_store: held)

      assert :ok = Scheduler.tick(ctx.scheduler, now: @now)
      assert_receive {:history_write, {heal_run, _tag}, _request}, 10_000
      ref = Process.monitor(heal_run)
      Process.exit(heal_run, :kill)
      assert_receive {:DOWN, ^ref, :process, ^heal_run, :killed}

      # The DOWN counts first and recovers the ask second: by its run, the
      # count is done.
      assert_receive {:run_started, %{trigger: "manual"}, _runner}, 10_000
      assert :ok = Scheduler.tick(ctx.scheduler, now: @now)
      refute_received {:telemetry, @heal_event, _m, %{phase: "delivery_failed"}}

      assert {:ok, %{state: "watching", delivery_status: "delivered", delivery_attempts: 0}} =
               get_heal(ctx, heal_id)
    end

    # A dead letter the Scheduler writes at a heal run's abnormal end concludes
    # a rerun's heal as the run's own would, and the same DOWN's recovery,
    # which comes after the count, asks for that rerun.
    test "a heal run killed before its send at the last attempt: dead letter, then the rerun",
         ctx do
      {_job, heal_id} = open_heal!(ctx)
      TelemetryCapture.attach([@heal_event], heal_id: heal_id)
      :ok = nineteen_attempts!(ctx, heal_id)
      {ctx, heal, heal_run} = held_conclusion!(ctx, heal_id)
      assert heal.delivery_attempts == 19

      plan = %{decision: "rerun", note: @note, read_outside: false, change: nil}

      :ok =
        Repo.job_heals_call({:decided, heal.id, heal.lease_token, plan, @now}, server: ctx.repo)

      Process.exit(heal_run, :kill)

      assert_receive {:telemetry, @heal_event, _m,
                      %{phase: "delivery_failed", dead_letter: true, attempts: 20}},
                     10_000

      assert_receive {:run_started, %{trigger: "manual"}, _runner}, 10_000

      assert_receive {:telemetry, @heal_event, _m, %{phase: "rerun", rerun_outcome: "started"}},
                     10_000

      assert {:ok, %{state: "watching", delivery_status: "dead_letter", rerun_outcome: "started"}} =
               get_heal(ctx, heal_id)
    end

    test "a second pass after a recovered ask asks for nothing more", ctx do
      {job, heal_id} = open_heal!(ctx)
      TelemetryCapture.attach([@heal_event], heal_id: heal_id)
      {ctx, heal, heal_run} = held_conclusion!(ctx, heal_id)
      :ok = conclude_rerun!(ctx, heal)

      ref = Process.monitor(heal_run)
      send(heal_run, :finish)
      assert_receive {:DOWN, ^ref, :process, ^heal_run, :normal}
      assert_receive {:run_started, %{trigger: "manual"}, runner}, 10_000
      assert_receive {:telemetry, @heal_event, _m, %{phase: "rerun", rerun_outcome: "started"}}

      # The rerun fails into a quiet retry, so the heal still watches on its
      # first conclusion and the job could start a run again by hand.
      :ok = settle_and_wait!(runner, provider_failed_attrs(1))
      assert {:ok, %{retry_at: %DateTime{}}} = Repo.get_job_retry(job.id, server: ctx.repo)
      :ok = reconcile!(ctx)

      refute_received {:run_started, _run, _runner}
      refute_received {:telemetry, @heal_event, _m, %{phase: "rerun"}}
      assert {:ok, %{state: "watching", rerun_outcome: "started"}} = get_heal(ctx, heal_id)
      assert {:ok, %{retry_at: %DateTime{}}} = Repo.get_job_retry(job.id, server: ctx.repo)
    end

    test "a live heal run between its conclusion and its ask is left alone, after a restart too",
         ctx do
      {_job, heal_id} = open_heal!(ctx)
      TelemetryCapture.attach([@heal_event], heal_id: heal_id)
      {ctx, heal, heal_run} = held_conclusion!(ctx, heal_id)
      :ok = conclude_rerun!(ctx, heal)

      :ok = reconcile!(ctx)
      refute_received {:run_started, _run, _runner}

      # A Scheduler that restarts alone tracks the run only once it adopts it.
      ctx = restart_scheduler!(ctx, heal_run_module: HeldHealRun)
      :ok = reconcile!(ctx)
      refute_received {:run_started, _run, _runner}
      assert {:ok, %{state: "watching", rerun_outcome: nil}} = get_heal(ctx, heal_id)

      # It ends normally with nothing recorded: its DOWN is the pass that asks.
      send(heal_run, :finish)
      assert_receive {:run_started, %{trigger: "manual"}, _runner}, 10_000
      assert_receive {:telemetry, @heal_event, _m, %{phase: "rerun", rerun_outcome: "started"}}
      assert {:ok, %{rerun_outcome: "started"}} = get_heal(ctx, heal_id)
    end

    test "a heal run that ended while no Scheduler watched it is asked for by the reconcile pass",
         ctx do
      {_job, heal_id} = open_heal!(ctx)
      TelemetryCapture.attach([@heal_event], heal_id: heal_id)
      {ctx, heal, heal_run} = held_conclusion!(ctx, heal_id)
      :ok = conclude_rerun!(ctx, heal)

      stop_supervised!(ctx.scheduler_id)
      ref = Process.monitor(heal_run)
      send(heal_run, :finish)
      assert_receive {:DOWN, ^ref, :process, ^heal_run, :normal}
      start_supervised!({Scheduler, ctx.scheduler_opts}, id: :recovering_scheduler)
      refute_received {:run_started, _run, _runner}

      :ok = reconcile!(ctx)
      assert_receive {:run_started, %{trigger: "manual"}, _runner}, 10_000
      assert_receive {:telemetry, @heal_event, _m, %{phase: "rerun", rerun_outcome: "started"}}
      assert {:ok, %{rerun_outcome: "started"}} = get_heal(ctx, heal_id)
    end

    # A rerun the Scheduler would ask for on its own initiative is held to the
    # freshness window its due runs and retries are: past it, no run starts,
    # and the heal watches the job's next run.
    test "a concluded rerun older than the run freshness window is recorded unanswered, not run",
         ctx do
      {_job, heal_id} = open_heal!(ctx)
      TelemetryCapture.attach([@heal_event], heal_id: heal_id)
      {clock, now_fn} = start_clock!()

      {ctx, heal, heal_run} =
        held_conclusion!(ctx, heal_id, clock: now_fn, run_freshness_window_seconds: 3_600)

      :ok = conclude_rerun!(ctx, heal)

      # The engine was away past the window before the run's end was seen.
      :ok = Agent.update(clock, fn _now -> DateTime.add(@now, 3_601, :second) end)
      send(heal_run, :finish)

      assert_receive {:telemetry, @heal_event, _m, %{phase: "rerun", rerun_outcome: outcome}},
                     10_000

      assert outcome == "unanswered"
      :ok = reconcile!(ctx)
      refute_received {:run_started, _run, _runner}
      assert {:ok, %{state: "watching", rerun_outcome: "unanswered"}} = get_heal(ctx, heal_id)
    end

    # A recovered rerun is a run of the Scheduler's own initiative, so it takes
    # a slot under the run ceiling as a due run does; with none free it is left
    # for the next pass.
    test "a recovered rerun waits for a free run slot: the next pass asks", ctx do
      {_job, heal_id} = open_heal!(ctx)
      TelemetryCapture.attach([@heal_event], heal_id: heal_id)
      {ctx, heal, heal_run} = held_conclusion!(ctx, heal_id, max_active_runs: 1)
      :ok = conclude_rerun!(ctx, heal)

      other = create_job!(ctx)
      assert {:ok, %{id: busy_id}} = Scheduler.run_now(ctx.scheduler, other.id, now: @now)
      assert_receive {:run_started, %{id: ^busy_id}, busy_runner}, 10_000

      ref = Process.monitor(heal_run)
      send(heal_run, :finish)
      assert_receive {:DOWN, ^ref, :process, ^heal_run, :normal}
      :ok = reconcile!(ctx)
      refute_received {:run_started, _run, _runner}
      assert {:ok, %{state: "watching", rerun_outcome: nil}} = get_heal(ctx, heal_id)

      :ok = settle_and_wait!(busy_runner, ok_attrs(1), :ok)
      :ok = reconcile!(ctx)
      assert_receive {:run_started, %{trigger: "manual", job_id: job_id}, _runner}, 10_000
      assert job_id == heal.job_id
      assert {:ok, %{rerun_outcome: "started"}} = get_heal(ctx, heal_id)
    end

    # The wait for a slot is no absence: the Scheduler looked all along, so the
    # freshness window does not run out on it.
    test "a recovered rerun that waits past the freshness window for a slot is still asked for",
         ctx do
      {_job, heal_id} = open_heal!(ctx)
      TelemetryCapture.attach([@heal_event], heal_id: heal_id)
      {clock, now_fn} = start_clock!()

      {ctx, heal, heal_run} =
        held_conclusion!(ctx, heal_id,
          clock: now_fn,
          max_active_runs: 1,
          run_freshness_window_seconds: 600
        )

      :ok = conclude_rerun!(ctx, heal)
      other = create_job!(ctx)
      assert {:ok, %{id: busy_id}} = Scheduler.run_now(ctx.scheduler, other.id, now: @now)
      assert_receive {:run_started, %{id: ^busy_id}, busy_runner}, 10_000

      ref = Process.monitor(heal_run)
      send(heal_run, :finish)
      assert_receive {:DOWN, ^ref, :process, ^heal_run, :normal}

      for minutes <- [5, 10, 15] do
        :ok = Agent.update(clock, fn _now -> DateTime.add(@now, minutes * 60, :second) end)
        :ok = reconcile_at_clock!(ctx)
      end

      refute_received {:run_started, _run, _runner}
      assert {:ok, %{state: "watching", rerun_outcome: nil}} = get_heal(ctx, heal_id)

      :ok = settle_and_wait!(busy_runner, ok_attrs(1), :ok)
      :ok = reconcile_at_clock!(ctx)
      assert_receive {:run_started, %{trigger: "manual", job_id: job_id}, _runner}, 10_000
      assert job_id == heal.job_id
      assert {:ok, %{rerun_outcome: "started"}} = get_heal(ctx, heal_id)
    end

    # The cue rule's check before a recovered ask is a read: one the store
    # could not answer says nothing of the job, so it is no refusal, and the
    # next pass asks again.
    test "a recovered rerun whose check could not be read is left for the next pass", ctx do
      {_job, heal_id} = open_heal!(ctx)
      TelemetryCapture.attach([@heal_event], heal_id: heal_id)
      fault = :"heal_verdict_repo_fault_#{System.unique_integer([:positive])}"
      start_supervised!({RepoFault, {fault, ctx.repo}})
      {ctx, heal, heal_run} = held_conclusion!(ctx, heal_id, repo: fault)
      :ok = conclude_rerun!(ctx, heal)

      job_read? = &match?({:get_scheduled_job, _id}, &1)
      :ok = RepoFault.arm(fault, job_read?, {:error, :busy}, self())

      {_result, _log} =
        with_log(fn ->
          send(heal_run, :finish)
          assert_receive {:repo_fault, :used, {:get_scheduled_job, _id}}, 10_000
          assert :ok = Scheduler.tick(ctx.scheduler, now: @now)
        end)

      refute_received {:run_started, _run, _runner}
      assert {:ok, %{state: "watching", rerun_outcome: nil}} = get_heal(ctx, heal_id)

      :ok = reconcile!(ctx)
      assert_receive {:run_started, %{trigger: "manual"}, _runner}, 10_000
      assert {:ok, %{rerun_outcome: "started"}} = get_heal(ctx, heal_id)
    end

    test "a run of the job created since the stamp is recorded as started; no second run starts",
         ctx do
      {job, heal_id} = open_heal!(ctx)
      TelemetryCapture.attach([@heal_event], heal_id: heal_id)
      {ctx, heal, heal_run} = held_conclusion!(ctx, heal_id)
      :ok = conclude_rerun!(ctx, heal)

      # The ask landed and its run started, then failed into a quiet retry;
      # what came of the ask was never recorded.
      assert {:ok, %{id: rerun_id}} = Scheduler.run_now(ctx.scheduler, job.id, now: @now)
      assert_receive {:run_started, %{id: ^rerun_id}, runner}, 10_000
      :ok = settle_and_wait!(runner, provider_failed_attrs(1))
      assert {:ok, %{retry_at: %DateTime{}}} = Repo.get_job_retry(job.id, server: ctx.repo)

      send(heal_run, :finish)

      assert_receive {:telemetry, @heal_event, _m,
                      %{phase: "rerun", rerun_outcome: "started", run_id: ^rerun_id}},
                     10_000

      :ok = reconcile!(ctx)
      refute_received {:run_started, _run, _runner}
      assert {:ok, %{state: "watching", rerun_outcome: "started"}} = get_heal(ctx, heal_id)
      assert {:ok, %{retry_at: %DateTime{}}} = Repo.get_job_retry(job.id, server: ctx.repo)
    end
  end

  # The heal's outbox as after nineteen failed sends, the next due now: one
  # claim and one counted write, with no heal run.
  defp nineteen_attempts!(ctx, heal_id) do
    opts = [server: ctx.repo]
    {:ok, %{id: ^heal_id} = heal} = Repo.job_heals_call({:claim, @now, @now}, opts)
    failure = %{attempts: 19, next_delivery_at: @now, error: "{:transport, :timeout}"}
    Repo.job_heals_call({:delivery_failed, heal_id, heal.lease_token, failure, @now}, opts)
  end

  # A Scheduler clock the test moves; it starts at `@now`.
  defp start_clock! do
    clock = start_supervised!({Agent, fn -> @now end}, id: :scheduler_clock)
    {clock, fn -> Agent.get(clock, & &1) end}
  end

  defp start_held_store! do
    held = :"heal_verdict_held_store_#{System.unique_integer([:positive])}"
    start_supervised!({HeldStore, {held, self()}})
    held
  end

  # The running Scheduler stopped and another started with `overrides`, under
  # the same registered name.
  defp restart_scheduler!(ctx, overrides) do
    stop_supervised!(ctx.scheduler_id)
    id = :"restarted_scheduler_#{System.unique_integer([:positive])}"
    start_supervised!({Scheduler, Keyword.merge(ctx.scheduler_opts, overrides)}, id: id)
    %{ctx | scheduler_id: id}
  end

  # A Scheduler whose heal runs are held: its pass claims the heal and hands
  # the test the claimed row and the run.
  defp held_conclusion!(ctx, heal_id, overrides \\ []) do
    ctx = restart_scheduler!(ctx, [heal_run_module: HeldHealRun] ++ overrides)
    assert :ok = Scheduler.tick(ctx.scheduler, now: @now)
    assert_receive {:heal_run, :started, %{id: ^heal_id} = heal, heal_run}, 10_000
    {ctx, heal, heal_run}
  end

  # The writes a heal run makes up to its concluding one, for a rerun: the
  # decision, the message, the mark of delivery (watching, `rerun_at` stamped).
  defp conclude_rerun!(ctx, heal) do
    plan = %{decision: "rerun", note: @note, read_outside: false, change: nil}
    opts = [server: ctx.repo]
    :ok = Repo.job_heals_call({:decided, heal.id, heal.lease_token, plan, @now}, opts)
    :ok = Repo.job_heals_call({:put_message, heal.id, heal.lease_token, "Rerun.", @now}, opts)
    :ok = Repo.job_heals_call({:delivered, heal.id, heal.lease_token, @now}, opts)

    assert {:ok, %{state: "watching", rerun_at: %DateTime{}, rerun_outcome: nil}} =
             get_heal(ctx, heal.id)

    :ok
  end

  # The reconcile tick, delivered by hand (the timers are off), and a call
  # after it, so its pass has run.
  defp reconcile!(ctx) do
    send(GenServer.whereis(ctx.scheduler), :reconcile_tick)
    Scheduler.tick(ctx.scheduler, now: @now)
  end

  # The same tick, its pass and no other at the Scheduler's own clock.
  defp reconcile_at_clock!(ctx) do
    scheduler = GenServer.whereis(ctx.scheduler)
    send(scheduler, :reconcile_tick)
    _state = :sys.get_state(scheduler)
    :ok
  end

  defp settle_and_wait!(runner, attrs, settle_by \\ {:failed, :provider}) do
    ref = Process.monitor(runner)
    send(runner, {:settle, attrs, settle_by})
    assert_receive {:DOWN, ^ref, :process, ^runner, _reason}, 10_000
    :ok
  end

  # A provider's failure before any tool, which a quiet retry takes.
  defp provider_failed_attrs(minutes) do
    at = DateTime.add(@now, minutes * 60, :second)
    text = "The model's provider was unavailable."

    %{
      status: "error",
      error: text,
      failure_kind: "provider_unavailable",
      completed_at: at,
      updated_at: at,
      heal_facts: %{failure_text: text, provider: nil}
    }
  end

  defp ok_attrs(minutes) do
    at = DateTime.add(@now, minutes * 60, :second)
    %{status: "ok", completed_at: at, updated_at: at, final_response: "Tides fetched."}
  end

  defp failed_attrs(minutes, kind) do
    at = DateTime.add(@now, minutes * 60, :second)
    text = "The run stopped before it finished: the process running it ended."

    %{
      status: "error",
      error: text,
      failure_kind: kind,
      completed_at: at,
      updated_at: at,
      heal_facts: %{failure_text: text, provider: nil}
    }
  end

  defp sent(ctx), do: Agent.get(ctx.channel, & &1)

  # A job of the owner's whose run failed, its heal open; its next run a day
  # on, so no due scan here runs it.
  defp open_heal!(ctx) do
    job = create_job!(ctx)
    open_heal_of!(ctx, job)
  end

  defp create_job!(ctx) do
    {:ok, job} =
      Registry.create_job(
        %{
          name: "Harbour tide table #{System.unique_integer([:positive])}",
          schedule: "every 1 hour",
          timezone: "UTC",
          task_prompt: "Fetch this morning's tides.",
          created_by_trust: "operator"
        },
        repo: ctx.repo,
        now: @created,
        scheduler: nil
      )

    job
  end

  defp open_heal_of!(ctx, job) do
    run_attrs = %{
      id: "run_#{System.unique_integer([:positive])}",
      job_id: job.id,
      session_id: "cron_#{job.id}_20310304_070000_a1b2c3",
      trigger: "schedule",
      status: "queued",
      claimed_at: @failed_at,
      delivery_status: "none",
      created_at: @failed_at,
      updated_at: @failed_at
    }

    patch = %{
      state: "running",
      next_run_at: DateTime.add(@failed_at, 86_400, :second),
      updated_at: @failed_at
    }

    {:ok, {_job, run}} = Repo.claim_job_now(job.id, patch, run_attrs, server: ctx.repo)

    attrs =
      Map.merge(run, %{
        status: "timeout",
        error: "wall-clock timeout after 600000ms",
        failure_kind: "time_limit",
        completed_at: @failed_at,
        updated_at: @failed_at,
        heal_facts: %{failure_text: "wall-clock timeout after 600000ms", provider: nil}
      })

    {:ok, {_run, _job, %{heal: {:opened, heal_id}}}} =
      Repo.settle_job_run(attrs, {:failed, :other}, server: ctx.repo)

    {job, heal_id}
  end

  defp get_heal(ctx, id), do: Repo.job_heals_call({:get, id}, server: ctx.repo)
end
