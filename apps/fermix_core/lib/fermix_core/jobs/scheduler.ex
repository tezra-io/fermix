defmodule FermixCore.Jobs.Scheduler do
  @moduledoc """
  Scheduler for durable scheduled jobs.

  Owns due-job discovery, atomic claim, run record creation, and dispatch to
  supervised scheduled-job runners.

  It also admits cue runs (M60 §9.2, `Jobs.CueAdmission`): on a wake
  (`cue_wake/1`, coalesced into one pass), on every due and reconcile tick, on
  a run's end and on `job_changed`, always after a due scan, so a cron run
  takes a freed slot before a cue run.

  The same pass moves watcher follow-ups on (M60_WATCHER_CODING_RUNS.md
  §4.2): it hands each new waiting card to `Cues.FollowUps.offer/2` in a task,
  then admits `starting` triggers into the cue share (`trigger: "watcher"`, a
  scheduled run's context) before cue runs take the slots left. A trigger its
  claim refuses goes to `Cues.FollowUps.refused/3` in a task, which tells an
  owner who confirmed it why it did not start.

  It starts the heal runs (M106 §5.4, `Jobs.HealRun`), one at a time in the
  engine, under the runner supervisor: after its due scan on every due and
  reconcile tick, and when a run or a heal run ends, it claims the oldest heal
  whose message is due (or whose heal run died and let its lease run out) and
  starts its run, which it monitors and never waits on. A heal run that
  survived a Scheduler restart is adopted, not doubled, with its heal's row
  read for the lease it holds. A heal run that ends abnormally is counted at
  its DOWN, before the claim and the recovery that follow it, as the attempt
  it was making, under that lease (`Jobs.HealRun.count_ended_run/3`). Its
  reconcile pass closes the heals that have waited seven days on the owner as
  `expired`.

  A heal run asks for a rerun after its concluding write, so a run that ends
  between the two, or before what came of its ask is recorded, leaves a heal
  watching for a rerun with no outcome. On that run's DOWN and on every
  reconcile pass, after it adopted the live heal runs, the Scheduler finds
  those heals, leaves alone any a heal run it tracks holds, and for each
  other reads the job's latest run: one created at or after the heal's
  `rerun_at` is the run that started, recorded with no ask; otherwise it asks
  for the rerun as the heal run does (the cue rule, then its own "run now"),
  unless the stamp is further back than the run freshness window, the bound
  its due runs and retries have: that one is recorded unanswered, and the heal
  watches the job's next run. Each is recorded and traced by
  `Jobs.HealRun.settle_rerun/3`.

  The run freshness window bounds how late a run may start because Fermix was
  away (stopped, or the computer asleep) when it came due. It is measured to
  the moment the Scheduler's current unbroken watch began (`note_pass/2`), not
  to now, so a run that came due under that watch and waited, for a run slot or
  for the job's previous run, starts late instead of being skipped.
  """

  use GenServer
  require Logger

  alias FermixCore.Agents.SkillRegistry
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Cues
  alias FermixCore.Cues.FollowUps
  alias FermixCore.Cues.Notices
  alias FermixCore.Jobs.CueAdmission
  alias FermixCore.Jobs.CueRun
  alias FermixCore.Jobs.Failure
  alias FermixCore.Jobs.HealCard
  alias FermixCore.Jobs.HealRun
  alias FermixCore.Jobs.Registry
  alias FermixCore.Jobs.Runner
  alias FermixCore.Jobs.RunnerSupervisor
  alias FermixCore.Jobs.Schedule
  alias FermixCore.Jobs.Telemetry, as: JobTelemetry
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Memory.Repo
  alias FermixCore.Timeouts

  @default_reconciliation_interval_ms 60_000
  @default_due_limit 20
  @default_run_freshness_window_seconds 3600

  # Wake-time burst smoothing: each newly started run is told to wait this much
  # per run already active before its first network call, capped, so a batch of
  # jobs due at the same minute doesn't slam the HTTP pool simultaneously.
  @runner_stagger_ms 250
  @max_startup_stagger_ms 5_000

  # A due tick that could not fully drain its work — a DB fault on any path, a
  # timer-lookup failure, admission backpressure, or a due job whose previous
  # run is still active — re-arms the next tick no sooner than this, so a
  # persistently past-due-but-unclaimable job can never spin the scheduler at
  # 0ms (Rule #2). One constant, no escalation ladder.
  @due_error_backoff_ms 5_000

  # Armed-delay ceiling. `Process.send_after/3` takes a bounded delay (it raises
  # ArgumentError past the OTP timer range), and a schedule is unbounded: "every
  # 3650 days" or a distant cron match name a wakeup months or years out. Cap the
  # armed delay at a day so the scheduler never depends on that range and never
  # sleeps on one months-long timer across suspends and clock changes. Firing
  # early is free: the due tick scans, finds nothing due, and re-arms with a
  # fresh (smaller) delay.
  @max_due_delay_ms 86_400_000

  # Crash-recovery scan bound: the most unsettled job_runs rows one
  # reconciliation pass inspects. Anything beyond this is picked up by the next
  # pass, so a large backlog can never make a single tick unbounded.
  @reconcile_run_limit 50

  # Error text for a run reaped by reconciliation. It names the cause in the run
  # row itself, so an operator reading the run sees why it ended with no process
  # behind it rather than a bare terminal status. A claim that lands after the
  # scheduler stopped waiting for the Repo also leaves a run with no runner.
  @reap_error "reaped: no live runner (daemon or scheduler restart, or a memory store that answered too late)"

  # Concurrent scheduled-run ceiling. When this many runs are already active the
  # tick claims nothing; due jobs stay "scheduled" and later ticks (armed at the
  # backoff floor above) or reconciliation claim them as slots free. The bounded
  # queue is the DB due scan itself — no separate queue structure.
  @max_active_runs 4

  # Heal runs at once in the engine (M106 §5.4), and how long a claimed heal
  # is held before a later pass may claim it again: well past the one send's
  # 60 s bound.
  @max_heal_runs 1
  @heal_lease_s 300

  @type state :: %{
          enabled?: boolean(),
          timer_enabled?: boolean(),
          repo: GenServer.server(),
          repo_opts: keyword(),
          capability_registry: GenServer.server(),
          skill_registry: GenServer.server(),
          runner_supervisor: Supervisor.supervisor(),
          runner_module: module(),
          adapter: module() | nil,
          adapter_opts: keyword(),
          delivery_adapter: module() | nil,
          delivery_opts: keyword(),
          delivery_channels: map() | keyword(),
          delivery_timeout_ms: non_neg_integer() | nil,
          output_base_dir: String.t() | nil,
          timeout_ms: pos_integer() | nil,
          inactivity_timeout_ms: pos_integer() | nil,
          runner_notify: pid() | nil,
          runner_delay_ms: non_neg_integer(),
          reconciliation_interval_ms: pos_integer(),
          run_freshness_window_seconds: pos_integer() | nil,
          watching_since: DateTime.t(),
          last_pass_at: DateTime.t(),
          due_limit: pos_integer(),
          max_active_runs: pos_integer(),
          due_timer: reference() | nil,
          due_delay_ms: non_neg_integer() | nil,
          reconciliation_timer: reference() | nil,
          run_monitors: map(),
          name: GenServer.name(),
          heal_runs: %{reference() => map()},
          heal_run_module: module(),
          heal_inbox_opts: keyword(),
          conversation_store: GenServer.server(),
          runs_known?: boolean(),
          clock: (-> DateTime.t()),
          cues_running?: (-> boolean()),
          cue_notice: (String.t(), atom(), map() -> term()),
          follow_up_offer: (map() -> term()),
          follow_up_refused: (map(), String.t() -> term()),
          follow_up_readiness: keyword(),
          cue_pending?: boolean()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, [{:name, name} | opts], name: name)
  end

  @spec tick(GenServer.server(), keyword()) :: :ok
  def tick(server \\ __MODULE__, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    GenServer.call(server, {:tick, now})
  end

  @spec job_changed(GenServer.server()) :: :ok
  def job_changed(server \\ __MODULE__) do
    GenServer.cast(server, :job_changed)
  catch
    :exit, {:noproc, _call} -> :ok
  end

  @doc """
  Wakes cue admission after passed deliveries commit (`Cues.wake_scheduler/0`).
  A cast: a burst of wakes sets one pending flag and is one admission pass. A
  scheduler that is not running drops it; the reconcile tick finds the cue.
  """
  @spec cue_wake(GenServer.server()) :: :ok
  def cue_wake(server \\ __MODULE__) do
    GenServer.cast(server, :cue_wake)
  end

  @doc """
  Claim and start an out-of-band ("run now") execution of a scheduled job.

  Reuses the same atomic claim, runner dispatch, and monitoring as the timed
  path; only the trigger is `"manual"`. A recurring job's `next_run_at` is left
  untouched (its cadence continues); a one-off run by hand is done and does not
  fire again at its instant. Returns the created run on success. `opts`:
  `:now`, and `:timeout`, how long the caller waits for the answer (5 s by
  default, the `GenServer.call/3` default); a caller that stops waiting has
  not been refused, since the Scheduler may still serve the call.
  """
  @spec run_now(GenServer.server(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def run_now(server \\ __MODULE__, job_id, opts \\ []) when is_binary(job_id) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    GenServer.call(server, {:run_now, job_id, now}, Keyword.get(opts, :timeout, 5_000))
  end

  @impl true
  def init(opts) do
    repo = Keyword.get(opts, :repo, Repo)
    clock = Keyword.get(opts, :clock, &DateTime.utc_now/0)
    started_at = clock.()

    state = %{
      # The name this Scheduler is registered under, which outlives it: a heal
      # run reaches the Scheduler running now by it, never by a pid.
      name: Keyword.fetch!(opts, :name),
      enabled?: Keyword.get(opts, :scheduler_enabled, jobs_config(:scheduler_enabled, true)),
      timer_enabled?: Keyword.get(opts, :timer_enabled, true),
      repo: repo,
      # Every Repo call this scheduler makes: a Repo that does not answer in time
      # is an error each path logs and retries, not an exit (`Repo.periodic_opts/2`).
      repo_opts:
        Repo.periodic_opts(repo, Keyword.get(opts, :repo_timeout_ms, Timeouts.repo_call())),
      capability_registry: Keyword.get(opts, :capability_registry, CapabilityRegistry),
      skill_registry: Keyword.get(opts, :skill_registry, SkillRegistry),
      runner_supervisor: Keyword.get(opts, :runner_supervisor, RunnerSupervisor),
      runner_module: Keyword.get(opts, :runner_module, Runner),
      adapter: Keyword.get(opts, :adapter),
      adapter_opts: Keyword.get(opts, :adapter_opts, []),
      delivery_adapter: Keyword.get(opts, :delivery_adapter),
      delivery_opts: Keyword.get(opts, :delivery_opts, []),
      delivery_channels:
        Keyword.get(opts, :delivery_channels, jobs_config(:delivery_channels, %{})),
      delivery_timeout_ms:
        Keyword.get(opts, :delivery_timeout_ms, jobs_config(:delivery_timeout_ms, 60_000)),
      output_base_dir: Keyword.get(opts, :output_base_dir),
      timeout_ms: Keyword.get(opts, :timeout_ms),
      inactivity_timeout_ms: Keyword.get(opts, :inactivity_timeout_ms),
      runner_notify: Keyword.get(opts, :runner_notify),
      runner_delay_ms: Keyword.get(opts, :runner_delay_ms, 0),
      reconciliation_interval_ms:
        Keyword.get(
          opts,
          :reconciliation_interval_ms,
          jobs_config(:reconciliation_interval_ms, @default_reconciliation_interval_ms)
        ),
      run_freshness_window_seconds:
        Keyword.get(
          opts,
          :run_freshness_window_seconds,
          jobs_config(:run_freshness_window_seconds, @default_run_freshness_window_seconds)
        ),
      # The Scheduler's unbroken watch over its due times, kept by `note_pass/2`.
      watching_since: started_at,
      last_pass_at: started_at,
      due_limit: Keyword.get(opts, :due_limit, @default_due_limit),
      max_active_runs: Keyword.get(opts, :max_active_runs, @max_active_runs),
      due_timer: nil,
      due_delay_ms: nil,
      reconciliation_timer: nil,
      run_monitors: %{},
      heal_runs: %{},
      heal_run_module: Keyword.get(opts, :heal_run_module, HealRun),
      # `Delivery.OwnerInbox.for_approval/2`'s seams for the heal runs (tests).
      heal_inbox_opts: Keyword.get(opts, :heal_inbox_opts, []),
      # `Jobs.HealCard.announce_ended/3`'s listener seam, for this Scheduler's
      # expiry, its runners' clean settles and its heal runs (tests).
      heal_card_opts: Keyword.get(opts, :heal_card_opts, []),
      conversation_store: Keyword.get(opts, :conversation_store, ConversationStore),
      # Whether the last reconcile scan succeeded, so the monitors hold every
      # surviving runner; set by `reconcile_active_runs/1`.
      runs_known?: false,
      clock: clock,
      cues_running?: Keyword.get(opts, :cues_running?, &Cues.running?/0),
      cue_notice: Keyword.get(opts, :cue_notice),
      follow_up_offer: Keyword.get(opts, :follow_up_offer),
      follow_up_refused: Keyword.get(opts, :follow_up_refused),
      # `Cues.FollowUpReadiness`' seams, handed to the hold check of every card
      # and every follow-up run (tests).
      follow_up_readiness: Keyword.get(opts, :follow_up_readiness, []),
      cue_pending?: false
    }

    state =
      state
      |> put_default_cue_notice()
      |> put_default_follow_up_offer()
      |> put_default_follow_up_refused()
      |> reconcile_active_runs()
      |> expire_waiting_heals()
      |> schedule_due_timer()
      |> schedule_reconciliation_timer()
      |> maybe_request_admission()

    {:ok, state}
  end

  @impl true
  def handle_call({:tick, %DateTime{} = now}, _from, state) do
    {:reply, :ok, state |> run_due_and_rearm(now) |> start_heal_run(now) |> admit_cue_runs(now)}
  end

  def handle_call({:run_now, job_id, %DateTime{} = now}, _from, state) do
    {reply, state} = manual_run(job_id, now, state)
    {:reply, reply, schedule_due_timer(state)}
  end

  @impl true
  def handle_cast(:job_changed, state) do
    {:noreply, state |> schedule_due_timer() |> maybe_request_admission()}
  end

  def handle_cast(:cue_wake, state) do
    {:noreply, request_admission(state)}
  end

  @impl true
  def handle_info(:due_tick, state) do
    now = state.clock.()
    {:noreply, state |> run_due_and_rearm(now) |> start_heal_run(now) |> admit_cue_runs(now)}
  end

  # Reconcile before scanning: a run freed here puts its job back to "scheduled",
  # so the same tick can claim it instead of waiting a further interval.
  def handle_info(:reconcile_tick, state) do
    now = state.clock.()

    state =
      state
      |> reconcile_active_runs()
      |> expire_waiting_heals()
      |> run_due_and_rearm(now)
      |> start_heal_run(now)
      |> recover_rerun_asks(now)
      |> admit_cue_runs(now)
      |> schedule_reconciliation_timer()

    {:noreply, state}
  end

  # The one admission pass a burst of requests coalesced into: a due scan
  # first, so a cron run takes a freed slot before a cue run.
  def handle_info(:cue_admit, state) do
    now = state.clock.()
    state = %{state | cue_pending?: false}
    {:noreply, state |> run_due_and_rearm(now) |> admit_cue_runs(now)}
  end

  # A heal run's end frees the one heal slot: the next due heal starts. One
  # that ended abnormally is counted first, under the lease it held, so a dead
  # letter written here is seen by the claim and the recovery after it; one
  # that ended after its rerun's concluding write with no outcome recorded has
  # its ask recovered.
  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when is_map_key(state.heal_runs, ref) do
    {heal, heal_runs} = Map.pop(state.heal_runs, ref)
    state = %{state | heal_runs: heal_runs}
    now = state.clock.()
    :ok = count_heal_run_end(heal, reason, now, state)
    {:noreply, state |> start_heal_run(now) |> recover_rerun_asks(now)}
  end

  # A run's end can have set its job a retry (M106 §5.3), from its runner's
  # settle or the crash settle here, so the due timer is armed again for the
  # earliest wakeup: one bounded store read per run. It can also have opened
  # a heal (§5.4), whose run may start now.
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.run_monitors, ref) do
      {nil, monitors} ->
        {:noreply, %{state | run_monitors: monitors}}

      {_run_info, monitors} when reason in [:normal, :shutdown] ->
        state = %{state | run_monitors: monitors}

        {:noreply,
         state
         |> schedule_due_timer()
         |> start_heal_run(state.clock.())
         |> maybe_request_admission()}

      {%{job_id: job_id, run_id: run_id}, monitors} ->
        state = %{state | run_monitors: monitors}

        {:noreply,
         run_id
         |> mark_run_crashed(job_id, reason, state)
         |> schedule_due_timer()
         |> start_heal_run(state.clock.())
         |> maybe_request_admission()}
    end
  end

  # A freed slot or a changed job may let a cue run start, but only while the
  # cue tree runs: otherwise nothing changes for a home without it.
  defp maybe_request_admission(state) do
    if state.enabled? and state.cues_running?.(), do: request_admission(state), else: state
  end

  defp request_admission(%{cue_pending?: true} = state), do: state

  defp request_admission(state) do
    send(self(), :cue_admit)
    %{state | cue_pending?: true}
  end

  defp admit_cue_runs(state, now) do
    if state.enabled? and state.cues_running?.() do
      state
      |> offer_follow_ups(now)
      |> admit_follow_up_runs(now)
      |> admit_cue_task_runs(now)
    else
      state
    end
  end

  defp admit_cue_task_runs(state, now) do
    opts = [repo_opts: state.repo_opts, cue_notice: state.cue_notice]

    state
    |> free_cue_slots()
    |> CueAdmission.claim(now, &cue_run_attrs(&1, now), opts)
    |> Enum.reduce(state, &start_cue_run/2)
  end

  # A card is a channel send, so each goes out in a task (`follow_up_offer`);
  # it needs no run slot.
  defp offer_follow_ups(state, now) do
    :ok =
      CueAdmission.offer_follow_ups(now, repo_opts: state.repo_opts, offer: state.follow_up_offer)

    state
  end

  # A trigger takes a cue-share slot ahead of the cue runs: the owner tapped
  # Run, or approved it to run on its own.
  defp admit_follow_up_runs(state, now) do
    opts =
      [
        repo_opts: state.repo_opts,
        notice: state.cue_notice,
        refused: state.follow_up_refused,
        capability_registry: state.capability_registry
      ] ++ state.follow_up_readiness

    state
    |> free_cue_slots()
    |> CueAdmission.claim_follow_ups(now, &follow_up_run_attrs(&1, now), opts)
    |> Enum.reduce(state, &start_follow_up_run/2)
  end

  # The cue share is counted from the monitors. After a reconcile scan that
  # failed (at init, a restart, or on a tick) they may miss cue runners that
  # survived a restart, which the run count (`active_run_count/1`) still
  # counts: the share would read as free and a cue run could take the last
  # slot (TLA cue_inbox CUE-2). So no cue run starts until a scan succeeds.
  # Cron runs keep their own rule, the ceiling on the run count.
  defp free_cue_slots(%{runs_known?: false}), do: 0

  defp free_cue_slots(state) do
    state
    |> active_run_count()
    |> CueAdmission.free_slots(state.run_monitors, state.max_active_runs)
  end

  # A watcher notice (C25's cap) is a channel send: it runs under the task
  # supervisor, so it never holds this loop. `Cues.Notices` sends each once per
  # window, so a notice asked for on every pass still goes once. Opt
  # `:cue_notice` replaces it (tests).
  defp put_default_cue_notice(%{cue_notice: nil} = state) do
    opts = [
      repo: state.repo,
      adapter: state.delivery_adapter,
      channels: state.delivery_channels,
      delivery_opts: state.delivery_opts,
      timeout_ms: state.delivery_timeout_ms
    ]

    clock = state.clock

    notice = fn watcher_id, kind, data ->
      send_notice = fn -> Notices.watcher(watcher_id, kind, data, [now: clock.()] ++ opts) end

      case Task.Supervisor.start_child(FermixCore.TaskSupervisor, send_notice) do
        {:ok, _pid} ->
          :ok

        {:error, reason} ->
          Logger.error("Watcher #{watcher_id} #{kind} notice did not start: #{inspect(reason)}")
      end
    end

    %{state | cue_notice: notice}
  end

  defp put_default_cue_notice(state), do: state

  defp cue_run_attrs(job_id, now) do
    %{id: job_id} |> run_attrs(now) |> Map.put(:trigger, "cue")
  end

  defp follow_up_run_attrs(job_id, now) do
    %{id: job_id} |> run_attrs(now) |> Map.put(:trigger, "watcher")
  end

  # The runner reads the trigger from its run id (`Cues.FollowUps.run_trigger/2`).
  defp start_follow_up_run(%{job: job, run: run}, state),
    do: start_or_mark_failed(job, run, state)

  # Each card is offered in its own task under the task supervisor, so a slow
  # channel never holds this loop. Opt `:follow_up_offer` replaces it (tests).
  defp put_default_follow_up_offer(%{follow_up_offer: nil} = state) do
    opts =
      [
        repo: state.repo,
        adapter: state.delivery_adapter,
        channels: state.delivery_channels,
        delivery_opts: state.delivery_opts,
        timeout_ms: state.delivery_timeout_ms,
        capability_registry: state.capability_registry
      ] ++ state.follow_up_readiness

    offer = fn trigger ->
      send_card = fn -> FollowUps.offer(trigger, opts) end

      case Task.Supervisor.start_child(FermixCore.TaskSupervisor, send_card) do
        {:ok, _pid} ->
          :ok

        {:error, reason} ->
          Logger.error("Follow-up card #{trigger.id} did not start: #{inspect(reason)}")
      end
    end

    %{state | follow_up_offer: offer}
  end

  defp put_default_follow_up_offer(state), do: state

  # A trigger refused before it started may be one the owner confirmed, whom
  # `Cues.FollowUps.refused/3` tells through a channel: in a task of its own,
  # as a card is offered. Opt `:follow_up_refused` replaces it (tests).
  defp put_default_follow_up_refused(%{follow_up_refused: nil} = state) do
    opts = [
      repo: state.repo,
      adapter: state.delivery_adapter,
      channels: state.delivery_channels,
      delivery_opts: state.delivery_opts,
      timeout_ms: state.delivery_timeout_ms
    ]

    refused = fn trigger, label ->
      tell = fn -> FollowUps.refused(trigger, label, opts) end

      case Task.Supervisor.start_child(FermixCore.TaskSupervisor, tell) do
        {:ok, _pid} ->
          :ok

        {:error, reason} ->
          Logger.error("Follow-up #{trigger.id}'s refusal was not told: #{inspect(reason)}")
      end
    end

    %{state | follow_up_refused: refused}
  end

  defp put_default_follow_up_refused(state), do: state

  # The runner reads the delivery from the run row (`cue_delivery_id`).
  defp start_cue_run(%{job: job, run: run}, state), do: start_or_mark_failed(job, run, state)

  # Crash recovery beyond the in-process monitor above. A daemon restart (or a
  # scheduler-subtree restart) drops every monitor while job_runs rows stay
  # "queued"/"running", and `ensure_no_active_job_run` then refuses every future
  # claim for those jobs — wedged forever, with no timer that ever reclaims them.
  # A runner past its final write can die the same way with its delivery still
  # "pending", which nothing else would ever settle. So the pass reads every
  # unsettled run. Liveness is the signal, never age: the runner supervisor is
  # the authority on which runs still exist. Runs it still holds are adopted;
  # the rest are failed through the same path a monitored crash takes.
  defp reconcile_active_runs(%{enabled?: false} = state), do: state

  defp reconcile_active_runs(state) do
    case Repo.unsettled_job_runs([limit: @reconcile_run_limit] ++ state.repo_opts) do
      {:ok, runs} ->
        live = live_runner_pids(state)
        Enum.reduce(runs, %{state | runs_known?: true}, &reconcile_active_run(&1, live, &2))

      {:error, reason} ->
        Logger.error(
          "Scheduled job run reconciliation scan failed: #{inspect(reason)}; " <>
            "no cue run starts until a scan succeeds."
        )

        %{state | runs_known?: false}
    end
  end

  defp reconcile_active_run(run, live, state) do
    case Map.fetch(live, run.id) do
      {:ok, pid} -> adopt_live_run(run, pid, state)
      :error -> reap_orphaned_run(run, state)
    end
  end

  # The run's process is alive but unmonitored: the scheduler restarted alone
  # (:rest_for_one starts the runner supervisor first, so runners survive it).
  # Monitor it now so its eventual exit is still marked. Monitoring an already
  # dead pid delivers :DOWN immediately, which the handler above treats as a
  # crash — the same outcome as reaping it here.
  defp adopt_live_run(run, pid, state) do
    if monitored_run?(state.run_monitors, run.id) do
      state
    else
      Logger.info("Scheduled job run #{run.id} adopted from a surviving runner")
      ref = Process.monitor(pid)
      put_in(state.run_monitors[ref], monitor_entry(run))
    end
  end

  defp monitored_run?(run_monitors, run_id) do
    Enum.any?(run_monitors, fn {_ref, %{run_id: id}} -> id == run_id end)
  end

  defp reap_orphaned_run(run, state) do
    Logger.warning("Scheduled job #{run.job_id} run #{run.id} #{@reap_error}")
    mark_run_failed(run.id, run.job_id, {:reaped, @reap_error}, state)
  end

  # Run ids of every process the runner supervisor still holds. The id is read
  # from the process-dictionary key the runner publishes in its own init
  # (`Runner.run_id/1`, a `Process.info/2` read), never by calling the runner: a
  # runner spends its whole run inside `handle_continue/2`, so a GenServer.call
  # would block the scheduler for the length of the run and time out into "not
  # alive" — reaping runs that are healthily executing.
  defp live_runner_pids(state) do
    state.runner_supervisor
    |> DynamicSupervisor.which_children()
    |> Enum.reduce(%{}, &put_live_runner/2)
  end

  defp put_live_runner({_id, pid, _type, _modules}, live) when is_pid(pid) do
    case Runner.run_id(pid) do
      nil -> live
      run_id -> Map.put(live, run_id, pid)
    end
  end

  # A child mid-restart has no pid to ask; the next pass sees it settled.
  defp put_live_runner({_id, _no_pid, _type, _modules}, live), do: live

  # One due tick, run then re-armed. The tick outcome — `:ok` (drained),
  # `:busy` (backpressure: the run ceiling, or a due job whose previous run is
  # still active), or `:error` (a fault on any path) — decides whether the next
  # timer floors at the backoff interval so a stuck past-due job never
  # hot-loops the scheduler.
  defp run_due_and_rearm(state, now) do
    {outcome, state} = state |> note_pass(now) |> run_due_jobs(now)
    schedule_due_timer(state, outcome)
  end

  # The Scheduler's own look at the clock, once a pass. Awake, passes come at
  # least once a reconcile interval, so a gap past the freshness window means
  # Fermix was away and a new watch begins. So does a clock set back to before
  # the watch began: every later due time would read as long before it.
  defp note_pass(%{run_freshness_window_seconds: nil} = state, _now), do: state

  defp note_pass(state, now) do
    away? = too_late?(state.last_pass_at, now, state.run_freshness_window_seconds)
    set_back? = DateTime.compare(now, state.watching_since) == :lt
    since = if away? or set_back?, do: now, else: state.watching_since

    %{state | watching_since: since, last_pass_at: now}
  end

  defp run_due_jobs(%{enabled?: false} = state, _now), do: {:ok, state}

  defp run_due_jobs(state, now) do
    case Repo.due_scheduled_jobs(now, [limit: state.due_limit] ++ state.repo_opts) do
      {:ok, jobs} ->
        Enum.reduce(jobs, {:ok, state}, &reduce_due_job(&1, now, &2))

      {:error, reason} ->
        Logger.error("Scheduled job due scan failed: #{inspect(reason)}")
        {:error, state}
    end
  end

  defp reduce_due_job(job, now, {outcome, state}) do
    {job_outcome, state} = claim_and_start(job, now, state)
    {merge_outcome(outcome, job_outcome), state}
  end

  # Most-severe wins: a fault dominates admission backpressure dominates a clean
  # drain, so the tick re-arms conservatively.
  defp merge_outcome(:error, _other), do: :error
  defp merge_outcome(_prev, :error), do: :error
  defp merge_outcome(:busy, _other), do: :busy
  defp merge_outcome(_prev, :busy), do: :busy
  defp merge_outcome(:ok, :ok), do: :ok

  # A job the scan found is due by its next run, its expiry or its retry (M106
  # §5.3). A due run is also the retry; a job due only by its retry runs it,
  # unless the retry is older than the freshness window, which drops it.
  defp claim_and_start(job, now, state) do
    cond do
      expired?(job, now) -> expire_job(job.id, now, state)
      stale?(job, state) -> skip_stale_job(job, now, state)
      not due?(job, now) and stale_retry?(job, state) -> drop_stale_retry(job, state)
      at_capacity?(state) -> {:busy, state}
      due?(job, now) -> claim_and_start_due_job(job, now, state)
      true -> claim_and_start_retry(job, now, state)
    end
  end

  defp due?(%{next_run_at: %DateTime{} = next_run_at}, now),
    do: DateTime.compare(next_run_at, now) != :gt

  defp due?(_job, _now), do: false

  # The stale-skip rule for a retry: one whose time is further back than the
  # window is not run, and the job's next run is the retry.
  defp stale_retry?(%{retry_at: %DateTime{} = retry_at}, state),
    do: too_late?(retry_at, state.watching_since, state.run_freshness_window_seconds)

  defp stale_retry?(_job, _state), do: false

  defp drop_stale_retry(job, state) do
    cutoff = DateTime.add(state.watching_since, -state.run_freshness_window_seconds, :second)

    case Repo.drop_stale_job_retry(job.id, cutoff, state.repo_opts) do
      :ok ->
        Logger.info(
          "Scheduled job #{job.id} dropped a stale retry due at " <>
            "#{DateTime.to_iso8601(job.retry_at)}; its next run is the retry"
        )

        {:ok, state}

      {:error, reason} ->
        Logger.error("Scheduled job #{job.id} stale retry drop failed: #{inspect(reason)}")
        {:error, state}
    end
  end

  # Aggregate admission: the tick claims nothing while the run ceiling is full.
  # The blocked due job stays "scheduled" and a later tick (armed at the backoff
  # floor) or reconciliation claims it once a slot frees.
  defp at_capacity?(state), do: active_run_count(state) >= state.max_active_runs

  # The runs live under the runner supervisor, counted by the run id each
  # runner publishes, as the reconcile pass tells them apart: a heal run
  # (M106 §5.4) is a child there too, and it is no run, so it takes none of
  # the run slots or the cue share. Its own bound is `@max_heal_runs`.
  defp active_run_count(state), do: state |> live_runner_pids() |> map_size()

  # When the daemon is down across a recurring job's fire time, its next_run_at
  # is left far in the past. Firing it now would run the job with a wall-clock
  # far from the one it was scheduled for, so a due time older than the freshness
  # window is skipped and the schedule advances to the next future occurrence.
  # A one-off `once` job has no next occurrence to advance to — dropping it would
  # silently lose a one-time request — so it runs late instead, never stale.
  defp stale?(%{schedule_kind: "once"}, _state), do: false

  defp stale?(%{next_run_at: %DateTime{} = next_run_at}, state),
    do: too_late?(next_run_at, state.watching_since, state.run_freshness_window_seconds)

  defp stale?(_job, _state), do: false

  # The one rule for a run the Scheduler would start on its own initiative: one
  # meant for a time further back than the freshness window, when the Scheduler
  # began the watch it is on (`note_pass/2`), is too late. A stale due run, a
  # stale retry and a recovered rerun (`recover_rerun_ask/3`) all read it; with
  # no window nothing is.
  defp too_late?(_at, _seen_at, nil), do: false

  defp too_late?(%DateTime{} = at, seen_at, window) when is_integer(window),
    do: DateTime.diff(seen_at, at, :second) > window

  defp skip_stale_job(job, now, state) do
    case advance_schedule(job, now) do
      {:ok, next_run_at} ->
        advance_stale_job(job, next_run_at, now, state)

      {:error, reason} ->
        Logger.error(
          "Scheduled job #{job.id} stale-skip schedule recompute failed; disabling: #{inspect(reason)}"
        )

        disable_job(job, schedule_error_message(reason), now, state)
    end
  end

  defp advance_schedule(job, now) do
    case Schedule.parse(job.schedule_expr, timezone: job.timezone, now: now) do
      {:ok, %{next_run_at: %DateTime{} = next_run_at}} -> {:ok, next_run_at}
      {:ok, _parsed} -> {:error, :no_future_run}
      {:error, reason} -> {:error, reason}
    end
  end

  # One guarded write, only while the job is still enabled, scheduled and due
  # at the instant the scan read (`Repo.advance_stale_scheduled_job/4`): a
  # pause, edit or removal landing since the scan keeps what it wrote, and the
  # job is left to it this tick. Only next_run_at moves; last_status and
  # last_run_at stay untouched because no run actually happened.
  defp advance_stale_job(job, next_run_at, now, state) do
    case Repo.advance_stale_scheduled_job(job, next_run_at, now, state.repo_opts) do
      {:ok, :unchanged} ->
        {:ok, state}

      {:ok, _advanced} ->
        Logger.info(
          "Scheduled job #{job.id} skipped a stale run due at " <>
            "#{DateTime.to_iso8601(job.next_run_at)}; next run at #{DateTime.to_iso8601(next_run_at)}"
        )

        {:ok, state}

      {:error, reason} ->
        Logger.error("Scheduled job #{job.id} stale-skip advance failed: #{inspect(reason)}")
        {:error, state}
    end
  end

  defp claim_and_start_due_job(job, now, state) do
    case claim_job_patch(job, now) do
      {:ok, job_patch} ->
        claim_patched_job(job, job_patch, now, state)

      # The claim patch fails only when the schedule expression/timezone no
      # longer parses. Retrying would re-fail forever, so the job is terminal:
      # disable it (edit then resume) rather than spin the due scan on it.
      {:error, reason} ->
        Logger.error(
          "Scheduled job #{job.id} schedule unparseable at claim; disabling: #{inspect(reason)}"
        )

        disable_job(job, schedule_error_message(reason), now, state)
    end
  end

  defp claim_patched_job(job, job_patch, now, state) do
    run_attrs = run_attrs(job, now)

    job.id
    |> Repo.claim_due_job(job_patch, run_attrs, now, claim_opts(state))
    |> start_claimed(job, state)
  end

  # A retry's run (M106 §5.3): the same claim, with `trigger: "retry"`, taking
  # the job without moving its next run.
  defp claim_and_start_retry(job, now, state) do
    run_attrs = job |> run_attrs(now) |> Map.put(:trigger, "retry")
    job_patch = %{state: "running", updated_at: now}

    job.id
    |> Repo.claim_retry_job(job_patch, run_attrs, now, claim_opts(state))
    |> start_claimed(job, state)
  end

  # A claim the next tick makes again: one the Repo reaches after this call
  # gave up is skipped, so no run is claimed that no runner starts.
  defp claim_opts(state), do: Keyword.put(state.repo_opts, :skip_when_late, true)

  defp start_claimed({:ok, {claimed_job, run}}, _job, state),
    do: {:ok, start_or_mark_failed(claimed_job, run, state)}

  # The previous run still holds the job (a resume put it back to "scheduled"
  # mid-run). Backpressure, not a clean drain: the re-arm floors at the
  # backoff, and the job is claimed once that run settles.
  defp start_claimed({:error, :already_running}, _job, state), do: {:busy, state}
  defp start_claimed({:error, :not_due}, _job, state), do: {:ok, state}

  defp start_claimed({:error, reason}, job, state) do
    Logger.error("Scheduled job #{job.id} claim failed: #{inspect(reason)}")
    {:error, state}
  end

  # Out-of-band manual run: claim immediately regardless of the schedule, keep
  # a recurring job's next_run_at so its cadence is undisturbed (a one-off is
  # consumed), and tag the run `trigger: "manual"`. The runner dispatch and
  # monitoring are the same as the timed path — no second execution path.
  defp manual_run(job_id, now, state) do
    case Repo.get_scheduled_job(job_id, state.repo_opts) do
      {:ok, job} -> manual_run_job(job, now, state)
      {:error, reason} -> {{:error, reason}, state}
    end
  end

  # Classify the already-fetched job for a precise error. The state is the
  # authoritative signal: a job mid-run carries state "running" (the claim sets
  # it atomically), so "already running" is reported distinctly from a paused,
  # disabled, or completed job. The in-transaction `ensure_no_active_job_run`
  # guard (shared with the due path) remains the atomic race-stop underneath.
  defp manual_run_job(job, now, state) do
    cond do
      expired?(job, now) -> {{:error, :expired}, state}
      not job.enabled? -> {{:error, :not_runnable}, state}
      job.state == "running" -> {{:error, :already_running}, state}
      job.state != "scheduled" -> {{:error, :not_runnable}, state}
      true -> claim_manual_run(job, now, state)
    end
  end

  defp claim_manual_run(job, now, state) do
    run_attrs = job |> run_attrs(now) |> Map.put(:trigger, "manual")
    job_patch = manual_claim_patch(job, now)
    # The owner is told the timeout and can ask again, so a claim the Repo
    # reaches after this call gave up is skipped rather than left runnerless.
    claim_opts = Keyword.put(state.repo_opts, :skip_when_late, true)

    case Repo.claim_job_now(job.id, job_patch, run_attrs, claim_opts) do
      {:ok, {claimed_job, run}} ->
        {{:ok, run}, start_or_mark_failed(claimed_job, run, state)}

      {:error, reason} ->
        {{:error, reason}, state}
    end
  end

  defp expired?(%{expires_at: nil}, _now), do: false

  defp expired?(%{expires_at: %DateTime{} = expires_at}, now) do
    DateTime.compare(now, expires_at) != :lt
  end

  # One guarded write, only while the job is still enabled and scheduled and
  # its expiry has passed (`Repo.expire_scheduled_job/3`): a pause, edit or
  # removal landing since the due scan keeps what it wrote. Its memory source
  # follows only a job this write expired.
  defp expire_job(job_id, now, state) do
    case Repo.expire_scheduled_job(job_id, now, state.repo_opts) do
      {:ok, :unchanged} ->
        {:ok, state}

      {:ok, expired_job} ->
        _ = mark_source_expired(expired_job, now, state.repo_opts)
        {:ok, state}

      {:error, reason} ->
        Logger.error("Scheduled job #{job_id} expiry update failed: #{inspect(reason)}")
        {:error, state}
    end
  end

  # Terminal state for a job whose schedule no longer parses (claim time or the
  # stale-skip recompute). One guarded write, only while the job is still
  # enabled, scheduled and carrying the schedule that failed to parse
  # (`Repo.disable_scheduled_job/4`), so a pause, an edit that fixed the
  # schedule, or a removal landing since the due scan keeps what it wrote. The
  # `state = 'scheduled'` due-scan filter then keeps a disabled job off every
  # future tick; `resume` re-parses and fails loudly if the schedule is still
  # broken.
  defp disable_job(job, error, now, state) do
    case Repo.disable_scheduled_job(job, error, now, state.repo_opts) do
      {:ok, _disabled_or_unchanged} ->
        {:ok, state}

      {:error, reason} ->
        Logger.error("Scheduled job #{job.id} disable update failed: #{inspect(reason)}")
        {:error, state}
    end
  end

  defp schedule_error_message(:no_future_run), do: "schedule has no future occurrence"
  defp schedule_error_message(reason), do: "schedule no longer parses: #{inspect(reason)}"

  defp start_or_mark_failed(job, run, state) do
    case start_runner(job, run, state) do
      {:ok, pid} ->
        ref = Process.monitor(pid)
        put_in(state.run_monitors[ref], monitor_entry(run))

      {:error, reason} ->
        Logger.error("Scheduled job #{job.id} runner start failed: #{inspect(reason)}")
        mark_run_crashed(run.id, job.id, reason, state)
    end
  end

  # A monitored run's trigger counts it against the cue share of the slots;
  # an adopted run's comes from its row, so a restart keeps the count.
  defp monitor_entry(run), do: %{job_id: run.job_id, run_id: run.id, trigger: run.trigger}

  defp claim_job_patch(%{schedule_kind: "once"} = _job, now) do
    {:ok, %{state: "running", next_run_at: nil, updated_at: now}}
  end

  defp claim_job_patch(job, now) do
    with {:ok, parsed} <- Schedule.parse(job.schedule_expr, timezone: job.timezone, now: now) do
      {:ok, %{state: "running", next_run_at: parsed.next_run_at, updated_at: now}}
    end
  end

  # A manual claim of a one-off consumes it the way a due claim does: a cleared
  # next_run_at is what the settle reads as "done" (Repo release_settled_job),
  # while an instant an edit sets mid-run survives it.
  defp manual_claim_patch(%{schedule_kind: "once"} = _job, now) do
    %{state: "running", next_run_at: nil, updated_at: now}
  end

  defp manual_claim_patch(_job, now), do: %{state: "running", updated_at: now}

  # The session id ends in a short random suffix, so two runs started in one
  # second never share a trace (M60 §9.6).
  defp run_attrs(job, now) do
    %{
      id: "run_#{random_id()}",
      job_id: job.id,
      session_id: "cron_#{job.id}_#{timestamp_id(now)}_#{session_suffix()}",
      trigger: "schedule",
      status: "queued",
      claimed_at: now,
      delivery_status: "none",
      created_at: now,
      updated_at: now
    }
  end

  # Per-run startup delay = how many runs are already active × the stagger step,
  # capped. Read at start time, so a batch fired back-to-back spreads out (run 1
  # waits 0, run 2 one step, …) without the scheduler ever blocking — the runner
  # does the waiting before its first network call.
  defp startup_stagger_ms(state) do
    min(active_run_count(state) * @runner_stagger_ms, @max_startup_stagger_ms)
  end

  defp start_runner(job, run, state) do
    opts =
      [
        runner_module: state.runner_module,
        repo: state.repo,
        capability_registry: state.capability_registry,
        skill_registry: state.skill_registry,
        job: job,
        run: run,
        adapter: state.adapter,
        adapter_opts: state.adapter_opts,
        delivery_adapter: state.delivery_adapter,
        delivery_opts: state.delivery_opts,
        delivery_channels: state.delivery_channels,
        delivery_timeout_ms: state.delivery_timeout_ms,
        output_base_dir: state.output_base_dir,
        timeout_ms: state.timeout_ms,
        inactivity_timeout_ms: state.inactivity_timeout_ms,
        notify: state.runner_notify,
        start_delay_ms: startup_stagger_ms(state),
        heal_card_opts: state.heal_card_opts
      ]

    case RunnerSupervisor.start_run(state.runner_supervisor, opts) do
      {:ok, pid} when is_pid(pid) -> {:ok, pid}
      {:ok, pid, _info} when is_pid(pid) -> {:ok, pid}
      :ignore -> {:error, :runner_ignored}
      {:error, reason} -> {:error, reason}
    end
  end

  defp mark_run_crashed(run_id, job_id, reason, state) do
    mark_run_failed(run_id, job_id, {:crashed, "runner crashed: #{inspect(reason)}"}, state)
  end

  # Shared terminal write for a run that ended without settling itself, whether
  # the scheduler watched it die (monitor) or found it abandoned (reconciliation).
  # The caller supplies the failure's kind (`Jobs.Failure`: `:crashed` or
  # `:reaped`) and the operator-facing cause; everything after is identical.
  defp mark_run_failed(run_id, job_id, {kind, error} = failure, state)
       when kind in [:crashed, :reaped] and is_binary(error) do
    now = state.clock.()

    case Repo.get_job_run(run_id, state.repo_opts) do
      {:ok, run} ->
        run |> mark_run_error(failure, now, state.repo_opts) |> report_cue_failure(state)

      {:error, :not_found} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Scheduled job #{job_id} run #{run_id} crash lookup failed: #{inspect(reason)}"
        )
    end

    state
  end

  # A cue run the scheduler settled `exhausted` will never run again, so the
  # owner gets its failure text once (M60 §9.4), with the mandate calls so far,
  # through `CueRun.report_final_failure/3`. The send runs under the task
  # supervisor: a channel send must never hold the scheduler's loop.
  defp report_cue_failure({:cue_exhausted, job, run}, state) do
    opts = [
      repo: state.repo,
      adapter: state.delivery_adapter,
      channels: state.delivery_channels,
      delivery_opts: Keyword.put(state.delivery_opts, :proactive_key, "job:#{run.id}"),
      timeout_ms: state.delivery_timeout_ms
    ]

    send_report = fn -> CueRun.report_final_failure(job, run, opts) end

    case Task.Supervisor.start_child(FermixCore.TaskSupervisor, send_report) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Cue run #{run.id}: its final failure report did not start: #{inspect(reason)}"
        )
    end
  end

  defp report_cue_failure(_settled, _state), do: :ok

  # A run that still holds its job is settled as "error" and its job released
  # in the same write (`Repo.settle_job_run/3`). A settled run whose delivery
  # never finished, whatever its status, gets only its delivery marked failed:
  # its job was released by its own settle. Any other row is already final.
  #
  # A cue run settles through `CueAdmission.settle/3`, which moves its delivery
  # by the run row (M60 §9.4). Only its final failure marks the memory source,
  # as the runner's own `mark_failed` does: a retried attempt writes nothing
  # the owner reads.
  #
  # The settle writes the failure's kind beside its error; the run row read
  # back keeps the first tool start its run's loop stored before that tool ran
  # (M106 §5.1).
  defp mark_run_error(%{status: status, trigger: "cue"} = run, {kind, error}, now, repo_opts)
       when status in ["queued", "running"] do
    attrs = Map.merge(run, crash_settle_fields(kind, error, now))

    case CueAdmission.settle(attrs, :scheduler, repo_opts) do
      {:ok, {settled, job, %{disposition: :exhausted}}} ->
        mark_source_error(job, now, repo_opts)
        {:cue_exhausted, job, settled}

      {:ok, {_run, _job, _retried_or_untouched}} ->
        :ok

      {:error, :run_not_active} ->
        fail_delivery_after_settle(run.id, error, now, repo_opts)

      {:error, reason} ->
        Logger.error("Scheduled job run #{run.id} crash settle failed: #{inspect(reason)}")
    end
  end

  # A scheduled run's crash settle decides its retry as the runner's does
  # (M106 §5.3, `:scheduler`): a run that died before any tool is retried, and
  # a retried failure leaves the memory source as it was. A failure not
  # retried goes to a heal (§5.4), told by its kind's sentence, since no
  # runner lived to write one. Its failure is traced on the run's `run_error`
  # bookend with the settlement.
  defp mark_run_error(%{status: status} = run, {kind, error}, now, repo_opts)
       when status in ["queued", "running"] do
    attrs =
      run
      |> Map.merge(crash_settle_fields(kind, error, now))
      |> Map.put(:heal_facts, %{failure_text: Failure.sentence(kind), provider: nil})

    case Repo.settle_job_run(attrs, :scheduler, repo_opts) do
      {:ok, {settled, job, settlement}} ->
        JobTelemetry.run_error(job, settled, "error", error, settlement)
        JobTelemetry.heal_settled(job, settled, settlement)
        mark_crash_source(job, settlement, now, repo_opts)

      # The runner's own settle landed after all (a call that timed out still
      # runs), so what may be left is that run's delivery.
      {:error, :run_not_active} ->
        fail_delivery_after_settle(run.id, error, now, repo_opts)

      {:error, reason} ->
        Logger.error("Scheduled job run #{run.id} crash settle failed: #{inspect(reason)}")
    end
  end

  defp mark_run_error(%{delivery_status: "pending"} = run, {_kind, error}, now, repo_opts) do
    mark_pending_delivery_failed(run, error, now, repo_opts)
  end

  defp mark_run_error(_final_run, _failure, _now, _repo), do: :ok

  defp mark_crash_source(_job, %{disposition: :retry}, _now, _repo_opts), do: :ok

  defp mark_crash_source(job, _settlement, now, repo_opts),
    do: mark_source_error(job, now, repo_opts)

  defp crash_settle_fields(kind, error, now) do
    %{
      status: "error",
      completed_at: now,
      error: error,
      failure_kind: Failure.stored(kind),
      updated_at: now
    }
  end

  defp fail_delivery_after_settle(run_id, error, now, repo_opts) do
    case Repo.get_job_run(run_id, repo_opts) do
      {:ok, %{delivery_status: "pending"} = run} ->
        mark_pending_delivery_failed(run, error, now, repo_opts)

      {:ok, _final_run} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Scheduled job run #{run_id} re-read after settle failed: #{inspect(reason)}"
        )
    end
  end

  defp mark_pending_delivery_failed(run, error, now, repo_opts) do
    run
    |> Map.merge(%{delivery_status: "failed", delivery_error: error, updated_at: now})
    |> Repo.upsert_job_run(repo_opts)
    |> case do
      {:ok, _run} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Scheduled job run #{run.id} pending delivery update failed: #{inspect(reason)}"
        )
    end
  end

  defp mark_source_error(job, now, repo_opts) do
    case Repo.get_memory_source(job.memory_source_id, repo_opts) do
      {:ok, source} ->
        source
        |> Map.merge(%{last_run_at: now, last_status: "error", updated_at: now})
        |> Repo.upsert_memory_source(repo_opts)
        |> log_source_write(job, "crash")

      {:error, :not_found} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Scheduled job source #{job.memory_source_id} crash update failed: #{inspect(reason)}"
        )
    end
  end

  defp mark_source_expired(job, now, repo_opts) do
    case Repo.get_memory_source(job.memory_source_id, repo_opts) do
      {:ok, source} ->
        source
        |> Map.merge(%{status: "expired", last_status: "expired", updated_at: now})
        |> Repo.upsert_memory_source(repo_opts)
        |> log_source_write(job, "expiry")

      {:error, :not_found} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Scheduled job source #{job.memory_source_id} expiry update failed: #{inspect(reason)}"
        )
    end
  end

  # The memory-source row only mirrors the job for display, so a refused write
  # is logged, like a failed lookup above, and the Scheduler carries on.
  defp log_source_write({:ok, _source}, _job, _path), do: :ok

  defp log_source_write({:error, reason}, job, path) do
    Logger.error(
      "Scheduled job source #{job.memory_source_id} #{path} status write failed: #{inspect(reason)}"
    )
  end

  # --- heals (M106 §5.4) ----------------------------------------------------

  # The one heal slot: a heal run that survived a Scheduler restart is
  # adopted first, so a pass never starts a second beside it.
  defp start_heal_run(%{enabled?: false} = state, _now), do: state

  defp start_heal_run(state, now) do
    state = adopt_heal_runs(state)

    if map_size(state.heal_runs) < @max_heal_runs,
      do: claim_heal_run(state, now),
      else: state
  end

  defp adopt_heal_runs(state) do
    monitored = heal_run_ids(state)

    state.runner_supervisor
    |> DynamicSupervisor.which_children()
    |> Enum.reduce(state, fn
      {_id, pid, _type, _modules}, acc when is_pid(pid) -> adopt_heal_run(acc, pid, monitored)
      _no_pid, acc -> acc
    end)
  end

  defp adopt_heal_run(state, pid, monitored) do
    case HealRun.heal_id(pid) do
      nil ->
        state

      heal_id ->
        if heal_id in monitored,
          do: state,
          else: put_in(state.heal_runs[Process.monitor(pid)], adopted_heal(heal_id, state))
    end
  end

  # A heal run this Scheduler did not start is tracked with its heal's row as
  # it reads it now, for the lease that run holds, so its abnormal end can be
  # counted. A read that fails leaves the lease unknown: that end is not
  # counted, and the lease runs out as it did before.
  defp adopted_heal(heal_id, state) do
    case Repo.job_heals_call({:get, heal_id}, state.repo_opts) do
      {:ok, heal} ->
        heal

      {:error, reason} ->
        Logger.warning(
          "Job heal #{heal_id}: the lease of its adopted heal run could not be read " <>
            "(#{inspect(reason)}), so an abnormal end of that run will not be counted"
        )

        %{id: heal_id}
    end
  end

  defp heal_run_ids(state), do: state.heal_runs |> Map.values() |> Enum.map(& &1.id)

  # A heal run that ended abnormally (a raise, an exit, a kill) was making an
  # attempt that did not deliver: it is counted on the heal under the lease
  # that run held, by the heal run's own count (`HealRun.count_ended_run/3`).
  # A normal end counted itself, or had nothing to count.
  defp count_heal_run_end(heal, reason, now, state) do
    if reason in [:normal, :shutdown] or match?({:shutdown, _}, reason) do
      :ok
    else
      Logger.warning("Job heal #{heal.id}: its heal run ended: #{inspect(reason)}")
      HealRun.count_ended_run(heal, reason, repo_opts: state.repo_opts, now: now)
    end
  end

  defp claim_heal_run(state, now) do
    lease_until = DateTime.add(now, @heal_lease_s, :second)

    case Repo.job_heals_call({:claim, now, lease_until}, state.repo_opts) do
      {:ok, nil} ->
        state

      {:ok, heal} ->
        start_claimed_heal(heal, state)

      {:error, reason} ->
        Logger.error("Job heal claim failed: #{inspect(reason)}")
        state
    end
  end

  # A heal run that cannot start leaves its heal claimed; the lease runs out
  # and a later pass claims it again. Its diagnosis (M106 §5.5) reads the
  # registries a run reads, models through the adapter a run is given (none
  # in production: the main route), and starts a rerun through this
  # Scheduler's own "run now", reached by this Scheduler's registered name:
  # a heal run lives under the runner supervisor and outlives a Scheduler
  # that restarts alone, so it must reach whichever Scheduler runs then.
  defp start_claimed_heal(heal, state) do
    opts = [
      runner_module: state.heal_run_module,
      heal: heal,
      repo: state.repo,
      conversation_store: state.conversation_store,
      delivery_opts: [adapter: state.delivery_adapter, channels: state.delivery_channels],
      inbox_opts: state.heal_inbox_opts,
      heal_card_opts: state.heal_card_opts,
      clock: state.clock,
      notify: state.runner_notify,
      capability_registry: state.capability_registry,
      skill_registry: state.skill_registry,
      scheduler: state.name,
      adapter: state.adapter,
      adapter_opts: state.adapter_opts
    ]

    case RunnerSupervisor.start_run(state.runner_supervisor, opts) do
      {:ok, pid} when is_pid(pid) ->
        put_in(state.heal_runs[Process.monitor(pid)], heal)

      {:ok, pid, _info} when is_pid(pid) ->
        put_in(state.heal_runs[Process.monitor(pid)], heal)

      :ignore ->
        Logger.error("Job heal #{heal.id}: its heal run did not start: ignored")
        state

      {:error, reason} ->
        Logger.error("Job heal #{heal.id}: its heal run did not start: #{inspect(reason)}")
        state
    end
  end

  # A heal watching for a rerun its run concluded and stamped, with no outcome
  # recorded (the moduledoc). A heal run this Scheduler tracks may still ask
  # or record, so its heal is left alone; both callers run
  # `start_heal_run/2` just before, in the same callback, which has adopted
  # any heal run that outlived a restart, so the tracked runs are all the
  # live ones. One read of at most 50 heals, then per heal one read of its
  # job's runs and at most one ask, an ask only while the run ceiling has a
  # free slot: the heals a pass leaves are the next pass's. The record lands
  # once only, so a later pass finds nothing to do.
  defp recover_rerun_asks(%{enabled?: false} = state, _now), do: state

  defp recover_rerun_asks(state, now) do
    state = note_pass(state, now)
    held = heal_run_ids(state)

    case Repo.job_heals_call(:unasked_reruns, state.repo_opts) do
      {:ok, heals} ->
        heals
        |> Enum.reject(&(&1.id in held))
        |> Enum.reduce(state, &recover_rerun_ask(&1, now, &2))

      {:error, reason} ->
        Logger.error("Job heal rerun recovery scan failed: #{inspect(reason)}")
        state
    end
  end

  # A run created since the stamp started from the heal run's ask (or on its
  # own since): asking again would start a second one beside it, or beside
  # the retry it failed into. So it is recorded as the one started.
  defp recover_rerun_ask(heal, now, state) do
    case run_since_stamp(heal, state) do
      {:ok, nil} ->
        ask_unless_late(heal, now, state)

      {:ok, run} ->
        Logger.warning(
          "Job heal #{heal.id}: what came of its rerun was never recorded, and run #{run.id} " <>
            "of its job started since, so that run is recorded as its rerun"
        )

        settle_recovered_rerun(heal, {:ok, run}, now, state)

      {:error, reason} ->
        Logger.error(
          "Job heal #{heal.id}: its job's runs could not be read for its rerun: #{inspect(reason)}"
        )

        state
    end
  end

  # A rerun is the Scheduler's to start on its own initiative, so it is held
  # to what a due run is: within the freshness window from its stamp
  # (`too_late?/3`), past which it is recorded unanswered and the heal
  # watches the job's next run; and under the run ceiling (`at_capacity?/1`),
  # with no free slot left for the next pass. The owner's "run now", and the
  # heal run's own ask that takes its path, are not held to the ceiling.
  defp ask_unless_late(heal, now, state) do
    cond do
      too_late?(heal.rerun_at, state.watching_since, state.run_freshness_window_seconds) ->
        late_s = DateTime.diff(now, heal.rerun_at, :second)
        settle_recovered_rerun(heal, {:too_late, late_s}, now, state)

      at_capacity?(state) ->
        leave_rerun(heal, "the run ceiling has no free slot", state)

      true ->
        ask_rerun(heal, now, state)
    end
  end

  # The job's latest run, when it was created at or after the heal's stamp.
  defp run_since_stamp(heal, state) do
    case Repo.list_job_runs(%{job_id: heal.job_id}, [limit: 1] ++ state.repo_opts) do
      {:ok, [run]} ->
        {:ok, if(DateTime.compare(run.created_at, heal.rerun_at) == :lt, do: nil, else: run)}

      {:ok, []} ->
        {:ok, nil}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The path the heal run's ask takes: the cue rule, then "run now", here this
  # Scheduler's own claim and start. Only a refusal of the check is recorded
  # (`Registry.run_now_refused?/1`); a check the store could not answer
  # leaves the heal for the next pass.
  defp ask_rerun(heal, now, state) do
    case Registry.check_run_now(heal.job_id, state.repo_opts) do
      :ok ->
        Logger.warning(
          "Job heal #{heal.id}: its rerun was concluded and what came of it was never " <>
            "recorded, so the Scheduler asks for it"
        )

        {result, state} = manual_run(heal.job_id, now, state)
        settle_recovered_rerun(heal, result, now, state)

      {:error, reason} ->
        if Registry.run_now_refused?(reason),
          do: settle_recovered_rerun(heal, {:not_asked, reason}, now, state),
          else: leave_rerun(heal, "its check could not be read: #{inspect(reason)}", state)
    end
  end

  defp leave_rerun(heal, why, state) do
    Logger.warning(
      "Job heal #{heal.id}: its concluded rerun, never recorded, is left for the next " <>
        "pass: #{why}"
    )

    state
  end

  defp settle_recovered_rerun(heal, result, now, state) do
    :ok =
      HealRun.settle_rerun(heal, result,
        repo_opts: state.repo_opts,
        now: now,
        timeout_ms: Keyword.fetch!(state.repo_opts, :timeout)
      )

    state
  end

  # One bounded statement: the heals waiting seven days on the owner close.
  defp expire_waiting_heals(%{enabled?: false} = state), do: state

  defp expire_waiting_heals(state) do
    case Repo.job_heals_call({:expire_waiting, state.clock.()}, state.repo_opts) do
      {:ok, heals} ->
        Enum.each(heals, &trace_expired/1)
        HealCard.announce_ended(Enum.map(heals, & &1.id), :expired, heal_card_opts(state))
        state

      {:error, reason} ->
        Logger.error("Job heal expiry failed: #{inspect(reason)}")
        state
    end
  end

  defp trace_expired(heal) do
    JobTelemetry.heal("closed", %{
      heal_id: heal.id,
      job_id: heal.job_id,
      subject_kind: heal.subject_kind,
      subject_id: heal.subject_id,
      failure_kind: heal.failure_kind,
      outcome: "expired"
    })
  end

  # A proposal's card the Fermix app shows is told its proposal expired (M106
  # §8); the store this Scheduler uses is the one read.
  defp heal_card_opts(state),
    do:
      [repo: state.repo] ++
        Keyword.take(state.repo_opts, [:timeout, :on_timeout]) ++ state.heal_card_opts

  defp schedule_due_timer(state, outcome \\ :ok) do
    cancel_timer(state.due_timer)

    if state.enabled? and state.timer_enabled? do
      {timer, delay_ms} = next_due_timer(state, outcome)
      %{state | due_timer: timer, due_delay_ms: delay_ms}
    else
      %{state | due_timer: nil, due_delay_ms: nil}
    end
  end

  # Returns the armed reference paired with the delay it was armed at, so state
  # records the delay the scheduler chose rather than the wall clock left on the
  # reference. `{nil, nil}` when nothing is scheduled and the tick was clean.
  defp next_due_timer(state, outcome) do
    case Repo.next_scheduled_job(state.repo_opts) do
      {:ok, job} when is_map(job) ->
        arm_due_timer(next_wakeup_at(job), outcome)

      {:ok, _none} ->
        backoff_timer(outcome)

      # The timer lookup itself failing is a fault: re-arm at the backoff floor
      # so the scheduler retries rather than going dark until reconciliation.
      {:error, reason} ->
        Logger.error("Scheduled job timer lookup failed: #{inspect(reason)}")
        arm(@due_error_backoff_ms)
    end
  end

  defp arm_due_timer(%DateTime{} = wakeup_at, outcome) do
    arm(due_delay_ms(wakeup_at, outcome))
  end

  defp arm_due_timer(nil, outcome), do: backoff_timer(outcome)

  defp backoff_timer(:ok), do: {nil, nil}
  defp backoff_timer(_outcome), do: arm(@due_error_backoff_ms)

  defp arm(delay_ms), do: {Process.send_after(self(), :due_tick, delay_ms), delay_ms}

  # The earliest of the job's next run, its expiry and its retry (M106 §5.3),
  # or nil when it has none of them.
  defp next_wakeup_at(job) do
    [job.next_run_at, job.expires_at, Map.get(job, :retry_at)]
    |> Enum.reject(&is_nil/1)
    |> Enum.min(DateTime, fn -> nil end)
  end

  defp schedule_reconciliation_timer(state) do
    cancel_timer(state.reconciliation_timer)

    if state.enabled? and state.timer_enabled? do
      timer = Process.send_after(self(), :reconcile_tick, state.reconciliation_interval_ms)
      %{state | reconciliation_timer: timer}
    else
      %{state | reconciliation_timer: nil}
    end
  end

  # A clean tick fires at the next wakeup (0ms floor for a past-due job). A tick
  # that errored, hit admission backpressure, or found a due job's previous run
  # still active re-arms no sooner than the backoff floor, so a persistently
  # past-due-but-unclaimable job cannot spin at 0ms.
  # The floor applies first, then the ceiling: the two never overlap (5s vs 24h),
  # so the order is only there to make the intent readable.
  defp due_delay_ms(next_run_at, outcome) do
    delay = max(DateTime.diff(next_run_at, DateTime.utc_now(), :millisecond), 0)

    case outcome do
      :ok -> min(delay, @max_due_delay_ms)
      _backoff -> delay |> max(@due_error_backoff_ms) |> min(@max_due_delay_ms)
    end
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer)

  defp random_id do
    8
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  defp session_suffix do
    3
    |> :crypto.strong_rand_bytes()
    |> Base.encode16(case: :lower)
  end

  defp timestamp_id(now) do
    Enum.map_join(
      [
        now.year,
        pad(now.month),
        pad(now.day),
        "_",
        pad(now.hour),
        pad(now.minute),
        pad(now.second)
      ],
      &to_string/1
    )
  end

  defp pad(value) when is_integer(value) and value < 10, do: "0#{value}"
  defp pad(value), do: value

  defp jobs_config(key, default) do
    :fermix_core
    |> Application.get_env(:jobs, [])
    |> Keyword.get(key, default)
  end
end
