defmodule FermixCore.Jobs.SchedulerHealsTest do
  # M106 §5.4: the Scheduler starts the heal runs, one at a time, after its due
  # scan on every pass and when a run ends; a heal run that ended abnormally
  # is counted as an attempt at its DOWN, and one no Scheduler saw die is
  # claimed again once its lease runs out; and its reconcile pass closes a
  # heal that has waited seven days. Every time is given to the Scheduler.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog, only: [with_log: 1]

  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Jobs.Failure
  alias FermixCore.Jobs.HealRun
  alias FermixCore.Jobs.Registry
  alias FermixCore.Jobs.RunnerSupervisor
  alias FermixCore.Jobs.Scheduler
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Memory.HistoryWriter
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.HealCards
  alias FermixTestSupport.RepoFault
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.TelemetryCapture

  @created ~U[2026-11-20 06:00:00.000000Z]
  @failed_at ~U[2026-11-20 07:10:00.000000Z]
  @now ~U[2026-11-20 07:30:00.000000Z]
  @lease_s 300
  # A heal's delivery attempts before its message is a dead letter
  # (`Jobs.HealRun`'s cap).
  @max_attempts 20

  # A heal run that labels itself as the real one does, reports, and waits for
  # the test to end it.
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
          send(notify, {:heal_run, :started, heal.id, self()})

          receive do
            :finish -> :ok
          end
        end)

      receive do
        {:labelled, ^pid} -> {:ok, pid}
      end
    end
  end

  # The held heal run, which first reports the card listener seam it was
  # started with.
  defmodule SeamHealRun do
    @moduledoc false

    def child_spec(opts),
      do: %{HeldHealRun.child_spec(opts) | start: {__MODULE__, :start_link, [opts]}}

    def start_link(opts) do
      seam = Keyword.get(opts, :heal_card_opts)
      send(Keyword.fetch!(opts, :notify), {:heal_run, :heal_card_opts, seam})
      HeldHealRun.start_link(opts)
    end
  end

  # The real heal run, which reports its pid once started, so a test can wait
  # for its end.
  defmodule ReportingHealRun do
    @moduledoc false

    def child_spec(opts) do
      %{
        id: {__MODULE__, Keyword.fetch!(opts, :heal).id},
        start: {__MODULE__, :start_link, [opts]},
        restart: :temporary
      }
    end

    def start_link(opts) do
      with {:ok, pid} <- HealRun.start_link(opts) do
        send(
          Keyword.fetch!(opts, :notify),
          {:heal_run, :started, Keyword.fetch!(opts, :heal).id, pid}
        )

        {:ok, pid}
      end
    end
  end

  # The Fermix app's chat, whose inbox read fails: while a phone is paired,
  # every heal run that resolves the owner's inbox ends there, before its
  # send. One raises and one exits as a call past its bound does, each once
  # the test tells it to, which is once the Scheduler monitors the run
  # (`await_watched!/2`). One never answers, so the test can kill the run
  # that waits on it.
  defmodule RaisingAppChannel do
    @moduledoc false
    def send_message(_destination, _text, _opts), do: :ok

    def owner_inbox do
      receive do
        :end_before_send -> raise("the app's inbox could not be read")
      end
    end
  end

  defmodule ExitingAppChannel do
    @moduledoc false
    def send_message(_destination, _text, _opts), do: :ok

    def owner_inbox do
      receive do
        :end_before_send ->
          exit({:timeout, {GenServer, :call, [:app_inbox, :owner_inbox, 5_000]}})
      end
    end
  end

  defmodule HangingAppChannel do
    @moduledoc false
    def send_message(_destination, _text, _opts), do: :ok
    def owner_inbox, do: Process.sleep(:infinity)
  end

  defmodule PairedPhone do
    @moduledoc false
    def send_message(_destination, _text, _opts), do: :ok
    def phone_paired?, do: true
  end

  # A runner that started a tool and died before it settled, so the
  # Scheduler's crash settle takes its run and no retry does.
  defmodule CrashAfterToolRunner do
    @moduledoc false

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

      pid =
        spawn_link(fn ->
          :ok = Repo.mark_job_run_tools_started(run.id, DateTime.utc_now(), server: repo)
          exit(:scheduled_runner_crashed)
        end)

      {:ok, pid}
    end
  end

  # A runner that publishes its run id as the real one does, reports, and
  # parks: a run that holds its slot until the test ends.
  defmodule ParkedRunner do
    @moduledoc false

    alias FermixCore.Jobs.Runner

    def child_spec(opts) do
      %{
        id: {__MODULE__, Keyword.fetch!(opts, :run).id},
        start: {__MODULE__, :start_link, [opts]},
        restart: :temporary
      }
    end

    def start_link(opts) do
      run = Keyword.fetch!(opts, :run)
      notify = Keyword.fetch!(opts, :notify)
      parent = self()

      pid =
        spawn_link(fn ->
          :ok = Runner.put_run_id(run.id)
          send(parent, {:labelled, self()})
          send(notify, {:job_runner, :started, run.id, run.job_id})

          receive do
            :never_sent -> :ok
          end
        end)

      receive do
        {:labelled, ^pid} -> {:ok, pid}
      end
    end
  end

  defmodule ScriptedChannel do
    @moduledoc false

    def send_message(destination, text, _opts) do
      destination |> String.to_existing_atom() |> Agent.update(&[text | &1])
    end
  end

  # The model a real heal run's diagnosis (stage S3) is given here: it gives no
  # decision, so the message goes from Fermix's facts alone. No network.
  defmodule NoDecisionModel do
    @moduledoc false

    @behaviour FermixCore.Providers.Adapter

    @impl true
    def chat(_messages, _capabilities, _opts) do
      {:ok,
       %{
         content: "",
         tool_calls: [],
         usage: %{prompt_tokens: 1, completion_tokens: 1, total_tokens: 2},
         model: "mock",
         provider_state: %{}
       }}
    end

    @impl true
    def continue(_state, _tool_results, opts), do: chat([], [], opts)

    @impl true
    def to_provider_tools(capabilities), do: capabilities

    @impl true
    def parse_tool_calls(_response), do: []

    @impl true
    def parse_response(response), do: response

    @impl true
    def supports_streaming?, do: false
  end

  setup do
    unique = System.unique_integer([:positive])
    dir = SafeRm.make_tmp_dir!("job-scheduler-heals")
    repo = :"scheduler_heals_repo_#{unique}"
    runner_supervisor = :"scheduler_heals_runners_#{unique}"

    start_supervised!(
      {Repo, name: repo, enabled: true, database_path: Path.join(dir, "memory.db")}
    )

    start_supervised!({RunnerSupervisor, name: runner_supervisor})
    on_exit(fn -> SafeRm.rm_rf!(dir) end)

    %{repo: repo, runner_supervisor: runner_supervisor}
  end

  test "one heal run at a time: the second heal waits for the first run to end", ctx do
    first = open_heal!(ctx, @failed_at)
    second = open_heal!(ctx, DateTime.add(@failed_at, 60, :second))
    # The first heal's lease holds at every pass here.
    scheduler = start_scheduler(ctx, clock: fn -> @now end)

    assert :ok = Scheduler.tick(scheduler, now: @now)
    assert_receive {:heal_run, :started, ^first, first_pid}

    assert :ok = Scheduler.tick(scheduler, now: @now)
    refute_received {:heal_run, :started, _heal, _pid}
    assert {:ok, %{state: "open"}} = get_heal(ctx, second)

    send(first_pid, :finish)
    assert_receive {:heal_run, :started, ^second, _second_pid}
  end

  # A death the Scheduler sees is an attempt it counts, so the heal is open
  # again on the delivery ladder (30 s after a first attempt).
  test "a heal run that died is counted and claimed again at its next delivery", ctx do
    heal = open_heal!(ctx, @failed_at)
    scheduler = start_scheduler(ctx, clock: fn -> @now end)
    TelemetryCapture.attach([[:fermix, :job, :heal]], heal_id: heal)

    assert :ok = Scheduler.tick(scheduler, now: @now)
    assert_receive {:heal_run, :started, ^heal, pid}

    {_result, _log} =
      with_log(fn ->
        Process.exit(pid, :kill)
        assert_receive {:telemetry, _event, _m, %{phase: "delivery_failed", attempts: 1}}
      end)

    assert :ok = Scheduler.tick(scheduler, now: DateTime.add(@now, 29, :second))
    refute_received {:heal_run, :started, _heal, _pid}

    assert :ok = Scheduler.tick(scheduler, now: DateTime.add(@now, 30, :second))
    assert_receive {:heal_run, :started, ^heal, _pid}
  end

  # One no Scheduler saw die leaves its lease to run out, and a later pass
  # claims the heal again.
  test "a heal run that died while no Scheduler watched it is claimed again once its lease runs out",
       ctx do
    heal = open_heal!(ctx, @failed_at)
    first = start_scheduler(ctx, clock: fn -> @now end)

    assert :ok = Scheduler.tick(first, now: @now)
    assert_receive {:heal_run, :started, ^heal, pid}
    stop_supervised!(first)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    second = start_scheduler(ctx, clock: fn -> @now end)

    assert :ok = Scheduler.tick(second, now: DateTime.add(@now, @lease_s - 1, :second))
    refute_received {:heal_run, :started, _heal, _pid}
    assert {:ok, %{state: "diagnosing", delivery_attempts: 0}} = get_heal(ctx, heal)

    assert :ok = Scheduler.tick(second, now: DateTime.add(@now, @lease_s, :second))
    assert_receive {:heal_run, :started, ^heal, _pid}
  end

  # HEAL-3: a heal run that ends before its send, however it ends, is an
  # attempt that did not deliver. One that ends abnormally (a raise, an exit
  # of a call past its bound, a kill) is counted by the Scheduler at its DOWN,
  # under the lease that run held, so one that keeps ending so is a dead
  # letter at the cap instead of being claimed again at every lease for good.
  for {ending, adapter} <- [
        raise: RaisingAppChannel,
        exit: ExitingAppChannel,
        kill: HangingAppChannel
      ] do
    @ending ending
    @adapter adapter

    test "a heal whose runs keep ending before their send (#{ending}) is a dead letter at the cap",
         ctx do
      heal = open_heal!(ctx, @failed_at)
      scheduler = start_scheduler(ctx, unsent_opts(ctx, fn -> @now end, @adapter))
      TelemetryCapture.attach([[:fermix, :job, :heal]], heal_id: heal)

      # Each attempt is claimed at the first moment the claim may take it: its
      # next delivery due.
      last =
        Enum.reduce(1..@max_attempts, @now, fn attempt, at ->
          {counted, row} = ended_attempt!(ctx, scheduler, heal, at, @ending)
          assert counted.error == counted_as(@ending)

          if attempt < @max_attempts do
            assert %{attempts: ^attempt, dead_letter: false} = counted
            assert %{state: "open", delivery_attempts: ^attempt, delivery_status: "pending"} = row
            row.next_delivery_at
          else
            assert %{dead_letter: true} = counted

            assert %{state: "waiting", delivery_status: "dead_letter", delivery_attempts: 20} =
                     row

            at
          end
        end)

      assert :ok = Scheduler.tick(scheduler, now: DateTime.add(last, 2 * @lease_s, :second))
      refute_received {:heal_run, :started, _heal, _pid}
    end
  end

  test "a heal whose run ends before its send a day after it opened is a dead letter", ctx do
    heal = open_heal!(ctx, @failed_at)
    day_on = DateTime.add(@failed_at, 86_400, :second)
    scheduler = start_scheduler(ctx, unsent_opts(ctx, fn -> day_on end, RaisingAppChannel))
    TelemetryCapture.attach([[:fermix, :job, :heal]], heal_id: heal)

    assert {%{dead_letter: true}, row} = ended_attempt!(ctx, scheduler, heal, day_on, :raise)

    assert %{state: "waiting", delivery_status: "dead_letter", delivery_attempts: 1} = row
  end

  # A heal run that outlived a Scheduler restart is adopted with its lease,
  # read from the heal's row, so its abnormal end is counted too.
  test "an adopted heal run that ends before its send is counted by the Scheduler that adopted it",
       ctx do
    heal = open_heal!(ctx, @failed_at)
    opts = unsent_opts(ctx, fn -> @now end, HangingAppChannel)
    first = start_scheduler(ctx, opts)
    TelemetryCapture.attach([[:fermix, :job, :heal]], heal_id: heal)

    assert :ok = Scheduler.tick(first, now: @now)
    assert_receive {:heal_run, :started, ^heal, pid}
    stop_supervised!(first)

    second = start_scheduler(ctx, opts)
    assert :ok = Scheduler.tick(second, now: @now)
    refute_received {:heal_run, :started, _heal, _pid}

    {_result, _log} =
      with_log(fn ->
        Process.exit(pid, :kill)

        assert_receive {:telemetry, _event, _m,
                        %{phase: "delivery_failed", attempts: 1, dead_letter: false}},
                       10_000
      end)

    assert {:ok, %{state: "open", delivery_attempts: 1}} = get_heal(ctx, heal)
  end

  # The lease of an adopted heal run is read from its heal's row. When that
  # read fails the lease is not known, so that run's abnormal end is not
  # counted: its lease runs out, and a later pass claims the heal again.
  test "an adopted heal run whose lease could not be read is not counted when it dies", ctx do
    heal = open_heal!(ctx, @failed_at)
    first = start_scheduler(ctx, clock: fn -> @now end)
    TelemetryCapture.attach([[:fermix, :job, :heal]], heal_id: heal)

    assert :ok = Scheduler.tick(first, now: @now)
    assert_receive {:heal_run, :started, ^heal, pid}
    stop_supervised!(first)

    {repo, second} = start_watched_scheduler(ctx, clock: fn -> @now end)
    lease_read? = &match?({:job_heals, {:get, ^heal}}, &1)
    :ok = RepoFault.arm(repo, lease_read?, {:error, :busy}, self())

    {_result, log} =
      with_log(fn ->
        assert :ok = Scheduler.tick(second, now: @now)
        assert_received {:repo_fault, :used, {:job_heals, {:get, ^heal}}}
        assert :ok = end_heal_run!(repo, second, pid, :kill, @now)
      end)

    assert log =~ "Job heal #{heal}: its heal run ended abnormally with its lease unknown"
    refute_received {:telemetry, _event, _m, %{phase: "delivery_failed"}}
    assert {:ok, %{state: "diagnosing", delivery_attempts: 0}} = get_heal(ctx, heal)

    assert :ok = Scheduler.tick(second, now: DateTime.add(@now, @lease_s, :second))
    assert_receive {:heal_run, :started, ^heal, _pid}
  end

  # An orderly stop ends a heal run with `:shutdown`: no attempt of its heal
  # failed, so none is counted, and its lease is left to run out.
  for reason <- [:shutdown, {:shutdown, :engine_stopping}] do
    @reason reason

    test "a heal run stopped with #{inspect(reason)} counts no attempt", ctx do
      heal = open_heal!(ctx, @failed_at)
      {repo, scheduler} = start_watched_scheduler(ctx, clock: fn -> @now end)
      TelemetryCapture.attach([[:fermix, :job, :heal]], heal_id: heal)

      assert :ok = Scheduler.tick(scheduler, now: @now)
      assert_receive {:heal_run, :started, ^heal, pid}

      assert :ok = end_heal_run!(repo, scheduler, pid, @reason, @now)

      refute_received {:telemetry, _event, _m, %{phase: "delivery_failed"}}
      assert {:ok, %{state: "diagnosing", delivery_attempts: 0}} = get_heal(ctx, heal)
    end
  end

  # The count is written under the lease the run held, so a run that counted
  # its own attempt (which lets the lease go) and then died is not counted a
  # second time: the row stays as the run left it, and nothing more is traced.
  test "a heal run that counted its own attempt and then died is not counted again", ctx do
    heal = open_heal!(ctx, @failed_at)
    {repo, scheduler} = start_watched_scheduler(ctx, clock: fn -> @now end)
    TelemetryCapture.attach([[:fermix, :job, :heal]], heal_id: heal)

    assert :ok = Scheduler.tick(scheduler, now: @now)
    assert_receive {:heal_run, :started, ^heal, pid}
    {:ok, %{lease_token: token}} = get_heal(ctx, heal)
    next = DateTime.add(@now, 30, :second)
    failure = %{attempts: 1, next_delivery_at: next, error: "{:transport, :timeout}"}
    :ok = Repo.job_heals_call({:delivery_failed, heal, token, failure, @now}, server: ctx.repo)

    {_result, _log} =
      with_log(fn -> assert :ok = end_heal_run!(repo, scheduler, pid, :kill, @now) end)

    refute_received {:telemetry, _event, _m, %{phase: "delivery_failed"}}

    assert {:ok,
            %{
              state: "open",
              delivery_attempts: 1,
              next_delivery_at: ^next,
              last_delivery_error: "{:transport, :timeout}"
            }} = get_heal(ctx, heal)
  end

  # A removed job takes its heal with it: a heal run that ends abnormally
  # after that has no row to count on, at the cap or a day on included, and
  # the log says so, with no later claim promised.
  test "a heal run that ends abnormally after its job was removed counts nothing, and says why",
       ctx do
    heal = open_heal!(ctx, @failed_at)
    {:ok, %{id: ^heal, job_id: job_id, lease_token: token}} = claim(ctx, @now)
    failure = %{attempts: 19, next_delivery_at: @now, error: "{:transport, :timeout}"}
    :ok = Repo.job_heals_call({:delivery_failed, heal, token, failure, @now}, server: ctx.repo)
    {repo, scheduler} = start_watched_scheduler(ctx, clock: fn -> @now end)

    assert :ok = Scheduler.tick(scheduler, now: @now)
    assert_receive {:heal_run, :started, ^heal, pid}
    :ok = Repo.delete_scheduled_job_if_idle(job_id, server: ctx.repo)

    {_result, log} = with_log(fn -> end_heal_run!(repo, scheduler, pid, :kill, @now) end)

    assert log =~ "Job heal #{heal}: its job was removed before its heal run ended"
    refute log =~ "Job heal #{heal}: its heal run's end could not be counted"
    assert {:error, :not_found} = get_heal(ctx, heal)
  end

  test "a run the Scheduler settles after its runner died opens a heal told by its kind", ctx do
    {:ok, job} = create_job(ctx)
    scheduler = start_scheduler(ctx, runner_module: CrashAfterToolRunner)

    {heal_id, _log} =
      with_log(fn ->
        assert {:ok, _run} = Scheduler.run_now(scheduler, job.id, now: @now)
        assert_receive {:heal_run, :started, heal_id, _pid}
        heal_id
      end)

    assert {:ok, %{subject_kind: "job", failure_kind: "crashed", failure_text: text}} =
             get_heal(ctx, heal_id)

    assert text == Failure.sentence(:crashed)
  end

  test "a heal open before the engine restarted is still sent", ctx do
    heal = open_heal!(ctx, @failed_at)
    channel = :"scheduler_heals_channel_#{System.unique_integer([:positive])}"

    start_supervised!(%{
      id: channel,
      start: {Agent, :start_link, [fn -> [] end, [name: channel]]}
    })

    store = start_store!(ctx)
    caps = :"scheduler_heals_caps_#{System.unique_integer([:positive])}"
    start_supervised!({CapabilityRegistry, name: caps})

    scheduler =
      start_scheduler(ctx,
        heal_run_module: HealRun,
        adapter: NoDecisionModel,
        capability_registry: caps,
        delivery_adapter: ScriptedChannel,
        conversation_store: store,
        heal_inbox_opts: [
          jobs_config: [],
          configured_owners: %{"telegram" => Atom.to_string(channel)}
        ]
      )

    TelemetryCapture.attach([[:fermix, :job, :heal]], heal_id: heal)
    assert :ok = Scheduler.tick(scheduler, now: @now)

    assert_receive {:telemetry, [:fermix, :job, :heal], _measurements, %{phase: "delivered"}},
                   10_000

    assert {:ok, %{state: "waiting", delivery_status: "delivered"}} = get_heal(ctx, heal)
    assert [_text] = Agent.get(channel, & &1)
  end

  # A heal run is no run: it takes none of the run slots the ceiling counts,
  # and its own bound is one at a time.
  test "a heal run alone never makes a due job wait at the ceiling", ctx do
    heal = open_heal!(ctx, @failed_at)

    scheduler =
      start_scheduler(ctx, runner_module: ParkedRunner, max_active_runs: 1, clock: fn -> @now end)

    assert :ok = Scheduler.tick(scheduler, now: @now)
    assert_receive {:heal_run, :started, ^heal, _pid}

    {:ok, due} = create_job(ctx)
    due_id = due.id
    assert :ok = Scheduler.tick(scheduler, now: @now)
    assert_receive {:job_runner, :started, _run_id, ^due_id}
  end

  test "four runs and one heal run are live together", ctx do
    heal = open_heal!(ctx, @failed_at)
    scheduler = start_scheduler(ctx, runner_module: ParkedRunner, clock: fn -> @now end)

    assert :ok = Scheduler.tick(scheduler, now: @now)
    assert_receive {:heal_run, :started, ^heal, _pid}

    due_ids = for _ <- 1..4, do: elem(create_job(ctx), 1).id
    assert :ok = Scheduler.tick(scheduler, now: @now)

    started =
      for _ <- due_ids do
        assert_receive {:job_runner, :started, _run_id, job_id}
        job_id
      end

    assert Enum.sort(started) == Enum.sort(due_ids)
    assert DynamicSupervisor.count_children(ctx.runner_supervisor).active == 5
  end

  test "the reconcile pass closes a heal that has waited seven days, and only that one", ctx do
    old = open_heal!(ctx, @failed_at)
    recent = open_heal!(ctx, DateTime.add(@failed_at, 60, :second))

    for {id, at} <- [{old, @now}, {recent, DateTime.add(@now, 86_400, :second)}] do
      {:ok, %{id: ^id, lease_token: token}} = claim(ctx, at)
      :ok = Repo.job_heals_call({:delivered, id, token, at}, server: ctx.repo)
    end

    # init reconciles synchronously inside start_supervised!.
    _scheduler = start_scheduler(ctx, clock: fn -> DateTime.add(@now, 7 * 86_400, :second) end)

    assert {:ok, %{state: "closed", outcome: "expired"}} = get_heal(ctx, old)
    assert {:ok, %{state: "waiting"}} = get_heal(ctx, recent)
  end

  # M106 §8 (stage S6): a proposal's card in the Fermix app is told it
  # expired when the pass closes its heal; a chat's card is told nothing.
  test "the pass that expires a proposal tells the app its card expired", ctx do
    test_pid = self()
    app = %{platform: "companion", chat_id: "main", user_id: "app"}
    %{heal: in_app} = HealCards.waiting_card!(ctx.repo, app)
    %{heal: in_chat} = HealCards.waiting_card!(ctx.repo, %{app | platform: "telegram"})
    listener = fn profile, id, outcome -> send(test_pid, {:card_ended, profile, id, outcome}) end
    days_on = DateTime.add(HealCards.delivered_at(), 7 * 86_400, :second)

    _scheduler =
      start_scheduler(ctx,
        clock: fn -> days_on end,
        heal_card_opts: [app_card_listener: listener]
      )

    for id <- [in_app.id, in_chat.id] do
      assert {:ok, %{state: "closed", outcome: "expired"}} = get_heal(ctx, id)
    end

    assert_receive {:card_ended, "main", id, :expired}
    assert id == in_app.id
    refute_received {:card_ended, _profile, _id, _outcome}
  end

  # A heal run tells the app that a card ended when its heal healed after
  # the card went out (HEAL-2), through the seam its Scheduler was given, as
  # the Scheduler's job runs do.
  test "a heal run is started with the card listener seam the Scheduler was given", ctx do
    _heal = open_heal!(ctx, @failed_at)
    listener = fn _profile, _id, _outcome -> :ok end

    scheduler =
      start_scheduler(ctx,
        clock: fn -> @now end,
        heal_run_module: SeamHealRun,
        heal_card_opts: [app_card_listener: listener]
      )

    assert :ok = Scheduler.tick(scheduler, now: @now)
    assert_receive {:heal_run, :heal_card_opts, [app_card_listener: ^listener]}
  end

  # A Scheduler whose real heal runs end before their send at the app's inbox
  # read (`adapter`), each run's clock `clock`, which no pass of its own
  # claims with: only a tick does.
  defp unsent_opts(ctx, clock, adapter) do
    caps = :"scheduler_heals_caps_#{System.unique_integer([:positive])}"
    start_supervised!({CapabilityRegistry, name: caps})

    [
      heal_run_module: ReportingHealRun,
      adapter: NoDecisionModel,
      capability_registry: caps,
      conversation_store: start_store!(ctx),
      clock: clock,
      heal_inbox_opts: [
        jobs_config: [delivery_channels: %{"companion" => adapter, "mobile" => PairedPhone}],
        configured_owners: %{"telegram" => "40017"}
      ]
    ]
  end

  # One attempt: a tick at `at` claims the heal and its run ends (killed here
  # for `:kill`); then the attempt the Scheduler counted that end as (the
  # failed delivery's trace, made once its write landed) and the heal as the
  # count left it.
  defp ended_attempt!(ctx, scheduler, heal, at, ending) do
    {counted, _log} =
      with_log(fn ->
        assert :ok = Scheduler.tick(scheduler, now: at)
        assert_receive {:heal_run, :started, ^heal, pid}
        await_watched!(pid, scheduler)
        end_before_send(pid, ending)

        assert_receive {:telemetry, _event, _m, %{phase: "delivery_failed"} = counted},
                       10_000

        counted
      end)

    {:ok, row} = get_heal(ctx, heal)
    {counted, row}
  end

  defp end_before_send(pid, :kill), do: Process.exit(pid, :kill)

  defp end_before_send(pid, ending) when ending in [:raise, :exit],
    do: send(pid, :end_before_send)

  # The Scheduler keeps an abnormal end by its kind, never its words.
  defp counted_as(:raise), do: "{:heal_run_ended, RuntimeError}"
  defp counted_as(:exit), do: "{:heal_run_ended, {:exit, :timeout}}"
  defp counted_as(:kill), do: "{:heal_run_ended, :killed}"

  # A Scheduler whose store calls pass through a stand-in the test can arm
  # (`FermixTestSupport.RepoFault`), in front of the test's Repo.
  defp start_watched_scheduler(ctx, opts) do
    repo = :"scheduler_heals_watched_repo_#{System.unique_integer([:positive])}"
    start_supervised!({RepoFault, {repo, ctx.repo}}, id: repo)
    {repo, start_scheduler(ctx, [repo: repo] ++ opts)}
  end

  # The Scheduler monitors a heal run before its tick answers, but ERTS may
  # hold that monitor while the answer goes at once, so a run ended on the
  # answer can be a DOWN that names no reason (`:noproc`). It is ended only
  # once it lists the Scheduler among its monitors.
  defp await_watched!(pid, scheduler, attempts \\ 10_000) do
    {:monitored_by, watchers} = Process.info(pid, :monitored_by)

    cond do
      GenServer.whereis(scheduler) in watchers ->
        :ok

      attempts == 0 ->
        flunk("the Scheduler never monitored its heal run")

      true ->
        # sleep: polls the run's monitors, which announce nothing
        Process.sleep(1)
        await_watched!(pid, scheduler, attempts - 1)
    end
  end

  # Ends a heal run the Scheduler monitors and returns once the Scheduler's
  # pass at its DOWN has run. That pass ends with its read of the heals
  # awaiting a rerun's ask, answered here as the store would answer it (none
  # does), and a call made after that read returns once the pass has.
  defp end_heal_run!(repo, scheduler, pid, reason, now) do
    awaiting? = &match?({:job_heals, :unasked_reruns}, &1)
    :ok = RepoFault.arm(repo, awaiting?, {:ok, []}, self())
    await_watched!(pid, scheduler)
    Process.exit(pid, reason)
    assert_receive {:repo_fault, :used, {:job_heals, :unasked_reruns}}, 10_000
    Scheduler.tick(scheduler, now: now)
  end

  defp start_scheduler(ctx, opts) do
    name = :"scheduler_heals_#{System.unique_integer([:positive])}"

    child =
      {Scheduler,
       [
         name: name,
         repo: Keyword.get(opts, :repo, ctx.repo),
         runner_supervisor: ctx.runner_supervisor,
         scheduler_enabled: true,
         timer_enabled: false,
         runner_module: Keyword.get(opts, :runner_module, CrashAfterToolRunner),
         heal_run_module: Keyword.get(opts, :heal_run_module, HeldHealRun),
         runner_notify: self(),
         cues_running?: fn -> false end
       ] ++
         Keyword.take(opts, [
           :clock,
           :adapter,
           :capability_registry,
           :delivery_adapter,
           :conversation_store,
           :heal_inbox_opts,
           :heal_card_opts,
           :max_active_runs
         ])}

    start_supervised!(child, id: name)
    name
  end

  defp start_store!(ctx) do
    tasks = :"scheduler_heals_tasks_#{System.unique_integer([:positive])}"
    writer = :"scheduler_heals_writer_#{System.unique_integer([:positive])}"
    store = :"scheduler_heals_store_#{System.unique_integer([:positive])}"
    start_supervised!({HistoryWriter, name: writer, task_supervisor: tasks})

    start_supervised!({ConversationStore, name: store, repo: ctx.repo, writer: writer})

    store
  end

  defp create_job(ctx) do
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
  end

  # A job of the owner's whose run failed at `failed_at`, its heal open.
  defp open_heal!(ctx, failed_at) do
    {:ok, job} = create_job(ctx)

    run_attrs = %{
      id: "run_#{System.unique_integer([:positive])}",
      job_id: job.id,
      session_id: "cron_#{job.id}_1",
      trigger: "manual",
      status: "queued",
      claimed_at: failed_at,
      delivery_status: "none",
      created_at: failed_at,
      updated_at: failed_at
    }

    # Its next run a day on, so no due scan here runs the job again.
    patch = %{
      state: "running",
      next_run_at: DateTime.add(failed_at, 86_400, :second),
      updated_at: failed_at
    }

    {:ok, {_job, run}} = Repo.claim_job_now(job.id, patch, run_attrs, server: ctx.repo)

    attrs =
      Map.merge(run, %{
        status: "timeout",
        error: "wall-clock timeout after 600000ms",
        failure_kind: "time_limit",
        completed_at: failed_at,
        updated_at: failed_at,
        heal_facts: %{failure_text: "wall-clock timeout after 600000ms", provider: nil}
      })

    {:ok, {_run, _job, %{heal: {:opened, id}}}} =
      Repo.settle_job_run(attrs, {:failed, :other}, server: ctx.repo)

    id
  end

  defp claim(ctx, now),
    do: Repo.job_heals_call({:claim, now, DateTime.add(now, @lease_s, :second)}, server: ctx.repo)

  defp get_heal(ctx, id), do: Repo.job_heals_call({:get, id}, server: ctx.repo)
end
