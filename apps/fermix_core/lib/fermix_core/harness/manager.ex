defmodule FermixCore.Harness.Manager do
  @moduledoc """
  Permanent GenServer that owns the local coding-harness run lifecycle
  (design §6.4, §9.2, §12.3).

  It coordinates one-shot admission, delivery and reconciliation through the machine ledger —
  the Jobs.Scheduler precedent, mirrored: stable process monitors temporary
  `Harness.Run` workers under `Harness.RunSupervisor` and terminalizes an
  abnormal DOWN. Responsibilities:

    * **Admission (`start_run/2`).** All lifecycle state is persisted before any
      OS spawn: build the adapter plan, resolve the canonical git worktree lock
      root, check the artifact quota and for an earlier run's unresolved change to
      auto-executing vendor config in its roots (`Harness.VendorConfig`), then
      `Ledger.admit` the row `starting` with the vendor-config fingerprint of its
      roots and of each directory down to its cwd (holding its workspace locks
      and a capacity slot) — and only then start the
      run under the supervisor, monitor it, and emit the single `run_start`
      event. Param/validation errors return `{:error, _}` with no row; the
      environmental blocks (`cli_unavailable`, `artifact_quota`,
      `vendor_config_changed`) are ledgered as
      `blocked` + delivered only for a scheduled origin (the owner must hear),
      while an attended chat gets the refusal inline (design §12.1 / spec D8).
    * **A run without an adapter** goes through Code: its process is a
      `Harness.SessionRun`, which asks Code for a session or for the next turn of
      one, and brings the outcome home from this machine's record of the run. Its
      row's `rail` is `code`, and all that is said here of admission, cancelling
      and the terminal write holds for it too. The work is not in that process, so
      one that is lost is started again (`@session_processes`), and after a restart
      each such row that is active has one, which reads the record before anything
      ends. Once the home's own record of the end is kept, this process tells the
      machine that the run's report was taken; a report that was not, because the
      engine stopped there, is taken as it starts again. What its harness asks is
      put to its chat by that process, and an answer given there comes back to it
      through this one (`answer/3`).
    * **Terminalization (`report_terminal`).** `Harness.Run` never writes the
      terminal ledger row — it reports to this process, which is the single
      terminal writer: `Ledger.terminalize` (the P0 `:already_terminal` guard is
      the idempotence backstop; the write also carries any change to
      the vendor config its admission fingerprinted), then
      `run_complete`/`run_error` telemetry, the untrusted-provenance memory
      write-back (completed only), and the outcome
      hand-off: a chat-origin run inside the chain cap re-enters its conversation
      through `Harness.Continuation` (§23.2), everything else takes one inline
      delivery attempt (`DeliveryWorker` owns every subsequent attempt). The
      terminal write also leases the row to that inline attempt
      (`next_delivery_at`, `handoff_lease_ms/0`), so the worker sees the row only
      after the lease ends. While the wall clock runs normally it does not race
      the hand-off; a sleep or clock jump past the lease mid-hand-off is the
      designed at-least-once duplicate. After the hand-off, outside the lease,
      the run's agent is marked signed out (reason `signed_out`) or its mark
      cleared (`completed`) in this machine's coding store (`Harness.SignIn`).
    * **Repair while running.** A store or home write that fails is repaired
      here without a restart, on one bounded schedule (`@repair_waits`). After
      any failed admission the boot path itself (`Ledger.recover_pending/1`)
      closes a claim the home never published (a store that answered too late
      leaves one, holding the run's folder and slot); a terminal write
      that failed is written again with the outcome the run reported. What is
      still not written after the last try is logged once and left to the next
      start's reconciliation. A pass that finds nothing to repair logs
      nothing; a repair that has to try again is logged once when that
      starts and once when it ends.
    * **Monitoring.** An abnormal `Harness.Run` DOWN with a still-active row →
      `failed/:run_crashed` + delivery, exactly mirroring the scheduler's monitor
      map + `:normal`/`:shutdown` drop-only handling.
    * **Boot reconciliation (`handle_continue`).** Non-terminal rows are
      finalized `interrupted` with resume guidance in the delivery, then a bounded
      artifact GC runs, sign-in marks whose sign-in file changed while the engine
      was down are deleted (`SignIn.check_all/1`), and the daily GC timer is
      armed. An interrupted row usually belongs to a run that died with the
      daemon, but it can belong to a run that finished and whose report was
      still queued in this process's mailbox when a restart took it (the report
      is a message, not a durable write). That run's result stays readable: its
      `result.txt` is untouched and `get_coding_run` returns it.

  GenServer callbacks stay thin; every branch delegates to a private function.
  """

  use GenServer

  require Logger

  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Delivery.Continuation, as: DeliveryContinuation
  alias FermixCore.Harness.Artifacts
  alias FermixCore.Harness.Config
  alias FermixCore.Harness.Consent
  alias FermixCore.Harness.Continuation
  alias FermixCore.Harness.Delivery
  alias FermixCore.Harness.Ledger
  alias FermixCore.Harness.MemoryWriteback
  alias FermixCore.Harness.Run
  alias FermixCore.Harness.RunSupervisor
  alias FermixCore.Harness.SessionRun
  alias FermixCore.Harness.SignIn
  alias FermixCore.Harness.Telemetry
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Harness.Workspace
  alias FermixCore.Memory.Repo

  @start_call_timeout_ms 60_000
  # Past the 15 s that Code has for each thing it is asked of a turn (`Executor.Live`).
  @answer_call_timeout_ms 60_000
  @default_gc_interval_ms 86_400_000

  # Matches `DeliveryWorker`'s ceiling for the same column.
  @delivery_error_max 500
  # The hand-off lease (§9.1): the terminal write sets `next_delivery_at` this far
  # ahead, so the DeliveryWorker, which selects only due rows, skips the row while
  # the Manager's inline first attempt runs. That holds while the wall clock runs
  # normally; a sleep or clock jump past the lease mid-hand-off lets a tick race
  # the resumed send, the designed at-least-once duplicate. The lease clock starts
  # before the terminal write is served, so the lease must outlast all of it up to
  # the delivery mark or dead letter: the terminal write (one Repo call), the
  # memory write-back (at most two), the inline watchdog
  # (`Delivery.deliver_timeout_ms/0`, 60 s, or `Continuation.dispatch_timeout_ms/0`,
  # 15 s), then the mark (one). Each Repo call is bounded by GenServer.call's 5 s
  # default, so the hand-off takes at most 80 s; 120 s leaves margin. A test locks
  # the invariant.
  @handoff_lease_ms 120_000
  # The repair's waits: about four minutes in all, past the coding tree's 60 s
  # restart cooldown (`Coding.Executor.RestartGuard`), then it gives up for this boot.
  @repair_waits [2_000, 4_000, 8_000, 16_000, 32_000, 60_000, 60_000, 60_000]
  # How many more processes a run that goes through Code has when its first is lost,
  # or reported what could not be written. Then it ends as any run that crashed, which
  # the machine's record still decides: while its turn is at work there the write is
  # refused and repaired, and where the turn has ended by then the row takes that end
  # without what the turn left, which the next start brings home (`follow_untaken/1`).
  @session_processes 5

  # The statuses of a row that has not ended. A row an earlier engine wrote for
  # a Codex Cloud task holds one of the last two.
  @active_statuses ~w(starting running submitting polling)

  @type run_id :: String.t()
  @type request :: %{
          required(:vendor) => String.t(),
          required(:prompt) => String.t(),
          required(:cwd) => String.t(),
          required(:ctx) => map(),
          required(:snapshot) => map(),
          required(:origin_session_id) => String.t(),
          # None for a harness whose runs go through Code.
          optional(:adapter) => module(),
          optional(:params) => map(),
          optional(:timeout_minutes) => pos_integer(),
          optional(:progress) => atom() | String.t(),
          optional(:continuation_depth) => non_neg_integer(),
          optional(:continued_from_run_id) => String.t() | nil,
          optional(:sole_continuation) => boolean(),
          # The vendor sessions another app has open, as the caller just read them.
          optional(:elsewhere) => %{String.t() => :working | :quiet}
        }

  # --- Public API ---------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Admits and starts a local run, returning its id. Refusals: `:max_active`
  (capacity), `{:workspace_locked, root}` (contention), `:cli_unavailable`
  (missing binary), `{:artifact_quota, detail}`, `{:vendor_config_changed,
  %{run_id, changes}}` (an earlier run's unresolved change to auto-executing
  vendor config in one of this run's roots, `Harness.VendorConfig`),
  `{:unknown_harness, name, names}` (none Code knows here, for a request without
  an adapter, with those it does: `Vendors.refusal/1` has the sentence), `:held_elsewhere` and `:external_writer` (the session it would go on in is
  open in another app, by `elsewhere`), or a plan/param error term.
  """
  @spec start_run(request(), GenServer.server()) :: {:ok, run_id()} | {:error, term()}
  def start_run(request, server \\ __MODULE__) when is_map(request) do
    GenServer.call(server, {:start_run, normalize_request(request)}, @start_call_timeout_ms)
  end

  @doc """
  Requests owner cancellation of an active run (terminalizes `cancelled`); `:ok`
  means cancelling. A tracked run is stopped through its `Harness.Run`. An
  active row this process no longer tracks (its terminal write failed, or
  the boot scan did) has no live run, and is terminalized `cancelled` right after
  the reply. A run that is already terminal is `{:error, :already_terminal}`; an
  unknown id is `{:error, :not_found}`; a ledger read error is `{:error, reason}`.
  """
  # The error is `term()` on purpose. A ledger read error is the Repo's own
  # reason, which no type constrains, and a union that ends in `term()`
  # swallows every reason listed beside it, for dialyzer and for a reader. The
  # doc above names the reasons this function adds itself: `:not_found` and
  # `:already_terminal`; any other is the ledger's.
  @spec cancel(run_id(), :owner, GenServer.server()) :: :ok | {:error, term()}
  def cancel(run_id, :owner, server \\ __MODULE__) when is_binary(run_id) do
    GenServer.call(server, {:cancel, run_id, :owner})
  end

  @doc """
  Passes the owner's answer, which the chat that run `run_id` is from gave, on to what the run's
  harness asked (`Coding.Home.Runs.answer/3`): `:ok` once the harness was given it. One for a run
  that waits for none any more is refused, as `:already_terminal` or `:stopping`, and so is one
  to a request that was answered or changed meanwhile. Whether an answer of which nothing was
  heard in time was given is `:outcome_unknown`.
  """
  @spec answer(run_id(), Executor.answer(), GenServer.server()) :: :ok | {:error, term()}
  def answer(run_id, %{decision_id: _, digest: _, answer: _} = answer, server \\ __MODULE__)
      when is_binary(run_id) do
    with {:ok, _accepted} <-
           GenServer.call(server, {:answer, run_id, answer}, @answer_call_timeout_ms),
         do: :ok
  catch
    :exit, reason ->
      Logger.warning("harness run #{run_id}: no word of an answer to it: #{inspect(reason)}")
      {:error, :outcome_unknown}
  end

  @doc """
  Cancels every active run (owner intent) and returns the count. The `/stop`
  third participant (spec C2 / D9) — global, not per-conversation.
  """
  @spec stop_all(GenServer.server()) :: %{cancelled: non_neg_integer()}
  def stop_all(server \\ __MODULE__) do
    GenServer.call(server, :stop_all)
  end

  @doc """
  Ledgers a `blocked/<reason>` outcome (with delivery) for a scheduled-origin
  run refused before admission — a `cwd` the sandbox denied
  (`:workspace_denied`) or an unapproved coding-agent launch (`:consent_required`,
  design §22). The tool layer checks these, and for a cron origin the owner must
  hear (design §12.1, spec D8); attended chat gets the refusal inline and never
  calls this. `block` carries `%{vendor, cwd, snapshot, origin_session_id,
  reason}`; always replies `:ok`.
  """
  @spec block_scheduled(map(), GenServer.server()) :: :ok
  def block_scheduled(block, server \\ __MODULE__) when is_map(block) do
    GenServer.call(server, {:block_scheduled, block})
  end

  @doc """
  How long the terminal write leases a row to the Manager's inline first
  delivery attempt before the `DeliveryWorker` may select it.
  """
  @spec handoff_lease_ms() :: pos_integer()
  def handoff_lease_ms, do: @handoff_lease_ms

  # --- GenServer ----------------------------------------------------------

  @impl true
  def init(opts) do
    {:ok, build_state(opts), {:continue, :reconcile}}
  end

  @impl true
  def handle_continue(:reconcile, %{timer_enabled?: false} = state), do: {:noreply, state}

  def handle_continue(:reconcile, state) do
    {:noreply,
     state |> reconcile() |> follow_untaken() |> run_gc() |> check_sign_ins() |> arm_gc_timer()}
  end

  @impl true
  def handle_call({:start_run, request}, _from, state) do
    {reply, state} = admit_and_start(request, state)
    {:reply, reply, state}
  end

  def handle_call({:cancel, run_id, :owner}, from, state) do
    case Map.get(state.runs, run_id) do
      nil -> cancel_untracked(run_id, from, state)
      run_info -> {:reply, :ok, request_cancel(state, run_id, run_info)}
    end
  end

  # Its own process answers the caller. While another takes its place the request waits in Code.
  def handle_call({:answer, run_id, answer}, from, state) do
    case Map.get(state.runs, run_id) do
      %{session: %{stop?: true}} ->
        {:reply, {:error, :stopping}, state}

      %{session: _, pid: pid} when is_pid(pid) ->
        :ok = SessionRun.answer(pid, from, answer)
        {:noreply, state}

      %{session: _} ->
        {:reply, {:error, :not_running}, state}

      _none_that_asks ->
        {:reply, {:error, :already_terminal}, state}
    end
  end

  def handle_call(:stop_all, _from, state) do
    stopping = Enum.reduce(state.runs, state, fn {id, info}, s -> request_cancel(s, id, info) end)
    {:reply, %{cancelled: map_size(state.runs)}, stopping}
  end

  def handle_call({:block_scheduled, block}, _from, state) do
    {:reply, :ok, ledger_block(block, Map.fetch!(block, :reason), state)}
  end

  @impl true
  def handle_info({:harness_report_terminal, run_id, status, fields}, state) do
    {:noreply, finalize_reported(state, run_id, status, fields)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    {:noreply, handle_down(ref, reason, state)}
  end

  def handle_info({:harness_repair, token}, %{repair: %{token: token}} = state) do
    {:noreply, repair_pass(state)}
  end

  def handle_info({:harness_repair, _stale}, state), do: {:noreply, state}

  def handle_info(:harness_gc, state) do
    {:noreply, state |> run_gc() |> arm_gc_timer()}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # --- Admission ----------------------------------------------------------

  defp admit_and_start(request, state) do
    case plan_for(request, state) do
      {:ok, plan} -> admit_with_plan(request, plan, state)
      {:error, :cli_unavailable} -> block_or_error(request, :cli_unavailable, state)
      {:error, reason} -> {{:error, reason}, state}
    end
  end

  # A run that goes through Code has no plan. Whether its harness can work with
  # nobody there is Code's to say as the run starts.
  defp plan_for(%{rail: "code", vendor: vendor}, state) do
    names = Harnesses.names(state.code_opts)
    if vendor in names, do: {:ok, nil}, else: {:error, {:unknown_harness, vendor, names}}
  end

  defp plan_for(request, _state), do: request.adapter.plan(request.params, request.ctx)

  defp admit_with_plan(request, plan, state) do
    with {:ok, root} <- Workspace.lock_root(plan_cwd(plan, request)),
         {:ok, request, plan} <- bind_resume(request, plan, root, state) do
      admit_with_worktree(request, plan, root, state)
    else
      {:error, reason} -> {{:error, reason}, state}
    end
  end

  # Authorization precedes dispatch, and the writer transaction checks it
  # again. The latter also closes the race with first use or a transfer.
  defp bind_resume(%{params: %{continue: true}} = request, plan, root, state),
    do: resolve_resume(request, plan, root, state, :latest)

  defp bind_resume(%{params: %{resume: id}} = request, plan, root, state) when is_binary(id),
    do: resolve_resume(request, plan, root, state, id)

  defp bind_resume(request, plan, _root, _state), do: {:ok, request, plan}

  # Code has the session it goes on in, and says whether it may as the run starts.
  defp resolve_resume(%{rail: "code"} = request, plan, root, state, ref) do
    with {:ok, session} <- Ledger.session_of(origin(request, root), ref, server: state.repo),
         :ok <- not_elsewhere(request.elsewhere[session.native_id]),
         do: {:ok, Map.put(request, :task_id, session.task_id), plan}
  end

  defp resolve_resume(request, plan, root, state, ref) do
    with {:ok, id} <- Ledger.resolve_resume(origin(request, root), ref, server: state.repo),
         :ok <- not_elsewhere(request.elsewhere[id]) do
      if id == ref,
        do: {:ok, Map.put(request, :native_resume, ref), plan},
        else: exact_resume(request, id, state)
    end
  end

  defp origin(request, root) do
    %{
      vendor: request.vendor,
      worktree_root: root,
      origin_kind: request.snapshot.origin_kind,
      origin_session_id: request.origin_session_id,
      parent_job_id: request.snapshot[:parent_job_id]
    }
  end

  # A session another app has open takes no run, whether that app works in it or
  # waits at its prompt.
  defp not_elsewhere(nil), do: :ok
  defp not_elsewhere(:working), do: {:error, :external_writer}
  defp not_elsewhere(:quiet), do: {:error, :held_elsewhere}

  defp exact_resume(request, id, state) do
    params = request.params |> Map.delete(:continue) |> Map.put(:resume, id)
    bound = %{request | params: params}

    with {:ok, plan} <- plan_for(bound, state),
         do: {:ok, Map.put(bound, :native_resume, id), plan}
  end

  defp admit_with_worktree(request, plan, worktree_root, state) do
    case Artifacts.admission_check(state.artifacts_opts) do
      :ok -> admit_past_vendor_config(request, plan, worktree_root, state)
      {:error, {:artifact_quota, _detail} = reason} -> block_or_error(request, reason, state)
    end
  end

  # GAP3-1: an earlier run's unresolved change to auto-executing vendor config in
  # one of this run's roots refuses the launch — an environmental block, so a
  # scheduled origin hears it. The tool layer turns the attended refusal into one
  # `/confirm` prompt. A ledger read error is not a block and returns as itself.
  defp admit_past_vendor_config(request, plan, worktree_root, state) do
    lock_roots = Enum.uniq([worktree_root | plan_extra_roots(plan)])

    case vendor_config_gate(lock_roots, state) do
      :ok ->
        admit_and_spawn(request, plan, worktree_root, lock_roots, state)

      {:error, {:vendor_config_changed, _change} = reason} ->
        block_or_error(request, reason, state)

      {:error, reason} ->
        {{:error, reason}, state}
    end
  end

  defp vendor_config_gate(lock_roots, state) do
    with {:ok, rows} <- Ledger.unresolved_vendor_config(server: state.repo) do
      rows
      |> Enum.filter(&VendorConfig.touches?(&1.vendor_config_changes, lock_roots))
      |> Enum.reduce_while(:ok, fn row, :ok -> settle_vendor_config(row, lock_roots, state) end)
    end
  end

  # A change the owner has since reverted or committed resolves on its own, and
  # is marked resolved, so a later edit of that file by the owner never revives it.
  # One left of files this run could not obey is for the runs that could.
  defp settle_vendor_config(row, lock_roots, state) do
    pending = VendorConfig.unresolved(row.vendor_config_changes)

    cond do
      pending == %{} ->
        clear_vendor_config(row, state)

      VendorConfig.touches?(pending, lock_roots) ->
        {:halt, {:error, {:vendor_config_changed, %{run_id: row.id, changes: pending}}}}

      true ->
        {:cont, :ok}
    end
  end

  defp clear_vendor_config(row, state) do
    case Ledger.clear_vendor_config(row.id, server: state.repo, resolution: :reverted) do
      {:ok, _row} -> {:cont, :ok}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  # The fingerprint rides the admitted row, persisted before the child spawns,
  # so even a run the daemon loses mid-flight is diffed at reconciliation.
  defp admit_and_spawn(request, plan, worktree_root, lock_roots, state) do
    run_id = Ledger.generate_id()

    attrs =
      request
      |> admit_attrs(plan, run_id, worktree_root, lock_roots, state)
      |> Map.put(:vendor_config, VendorConfig.fingerprint(lock_roots, plan_cwd(plan, request)))

    case admit(attrs, state) do
      {{:ok, row}, state} -> launch(row, plan, request, state)
      {{:error, reason}, state} -> {{:error, reason}, state}
    end
  end

  defp launch(%{rail: "code"} = row, _plan, request, state) do
    limit_ms = max_duration_ms(request)
    Telemetry.run_start(row, request.prompt, limit_ms)
    work = SessionRun.work_of(request, limit_ms)
    told = %{progress: request.progress, notice_fn: build_notice_fn(row, state)}
    {{:ok, row.id}, follow(state, row, row |> session_args(work, state) |> Map.merge(told))}
  end

  defp launch(row, plan, request, state) do
    case RunSupervisor.start_run(state.run_supervisor, build_run_args(row, plan, request, state)) do
      {:ok, pid} ->
        {{:ok, row.id}, track_started(state, row, pid, request)}

      {:error, reason} ->
        Logger.error("harness run #{row.id} failed to start: #{inspect(reason)}")
        {{:error, reason}, terminalize_and_notify(state, row.id, crash_outcome(), nil)}
    end
  end

  defp track_started(state, row, pid, request) do
    Telemetry.run_start(row, request.prompt, max_duration_ms(request))
    monitored(state, row.id, pid, %{vendor_config: row.vendor_config})
  end

  defp monitored(state, run_id, pid, run_info) do
    ref = Process.monitor(pid)
    run_info = Map.merge(run_info, %{pid: pid, ref: ref})

    %{
      state
      | runs: Map.put(state.runs, run_id, run_info),
        run_monitors: Map.put(state.run_monitors, ref, run_id)
    }
  end

  # --- A run that goes through Code ----------------------------------------

  # `session` is all its process needs, so another can take up where one was lost.
  defp follow(state, row, session) do
    run_info = %{
      pid: nil,
      ref: nil,
      vendor_config: row.vendor_config,
      session: session,
      processes: @session_processes
    }

    follow(%{state | runs: Map.put(state.runs, row.id, run_info)}, row.id)
  end

  defp follow(state, run_id) do
    run_info = Map.fetch!(state.runs, run_id)

    case RunSupervisor.start_session_run(state.run_supervisor, run_info.session) do
      {:ok, pid} -> monitored(state, run_id, pid, run_info)
      {:error, reason} -> repair(state, %{run_id => {:follow, reason}})
    end
  end

  # Its process is gone, or what it reported could not be written. The next one
  # goes by the machine's record, as this one did, and the repair's wait is its.
  defp follow_later(state, run_id, %{processes: 0} = run_info, _reason) do
    outcome = with_vendor_config_changes(crash_outcome(), run_id, run_info, state)
    terminalize_and_notify(state, run_id, outcome, run_info)
  end

  defp follow_later(state, run_id, run_info, reason) do
    Logger.warning("harness run #{run_id} needs another process: #{inspect(reason)}")
    state = drop_run(state, run_id, run_info)
    left = %{run_info | pid: nil, ref: nil, processes: run_info.processes - 1}
    state = %{state | runs: Map.put(state.runs, run_id, left)}
    repair(state, %{run_id => {:follow, reason}})
  end

  defp session_args(row, work, state) do
    %{
      row: row,
      work: work,
      stop?: false,
      manager: self(),
      repo: state.repo,
      runs_root: Keyword.get(state.artifacts_opts, :runs_root),
      code: state.code_opts,
      question_fn: fn text -> Delivery.question(row, text, state.delivery_opts) end,
      confirmations: state.request_confirmations,
      waits_ms: state.code_waits_ms
    }
  end

  # Environmental blocks (spec D8): a scheduled origin ledgers a `blocked` row and
  # delivers it (the owner must hear); an attended chat gets the refusal inline in
  # the tool result, so no row is written.
  defp block_or_error(%{snapshot: %{origin_kind: "scheduled"}} = request, reason, state) do
    {{:error, reason}, ledger_block(request, reason, state)}
  end

  defp block_or_error(_request, reason, state), do: {{:error, reason}, state}

  defp ledger_block(request, reason, state) do
    run_id = Ledger.generate_id()
    attrs = admit_attrs(request, nil, run_id, request.cwd, [], state)

    case admit(attrs, state) do
      {{:ok, _row}, state} -> terminalize_and_notify(state, run_id, block_outcome(reason), nil)
      {{:error, admit_error}, state} -> log_block_unledgered(run_id, reason, admit_error, state)
    end
  end

  defp log_block_unledgered(run_id, reason, admit_error, state) do
    Logger.warning(
      "harness block #{run_id} (#{inspect(reason)}) could not be ledgered: #{inspect(admit_error)}"
    )

    state
  end

  # `plan` is `nil` for a `cli_unavailable` block (no plan was produced); the row
  # then carries no lock roots and the request-level `cwd`/vendor.
  defp admit_attrs(request, plan, run_id, worktree_root, lock_roots, state) do
    snapshot = request.snapshot

    %{
      id: run_id,
      vendor: request.vendor,
      # A block the tool layer asks for (`block_scheduled/2`) names none.
      rail: Map.get(request, :rail, "local"),
      status: "starting",
      cwd: plan_cwd(plan, request),
      worktree_root: worktree_root,
      lock_roots: lock_roots,
      artifacts_dir: artifacts_dir_for(run_id, state.artifacts_opts),
      resumable: plan_resumable(plan),
      resume: Map.get(request, :native_resume),
      origin_kind: Map.fetch!(snapshot, :origin_kind),
      origin_session_id: request.origin_session_id,
      # The launching turn's chain depth (0 for an owner-typed request), so this
      # run's own completion knows whether it may continue (§23.2). A `block`
      # request carries none.
      continuation_depth: Map.get(request, :continuation_depth, 0),
      # The finished run whose follow-up turn launched this one, so the access
      # gate continues each finished run as one run at most; a run it
      # dispatched as the chain's next is admitted only as that run's first
      # child, checked inside the admit.
      continued_from_run_id: Map.get(request, :continued_from_run_id),
      sole_continuation: Map.get(request, :sole_continuation, false),
      parent_job_id: Map.get(snapshot, :parent_job_id),
      delivery_mode: Map.fetch!(snapshot, :delivery_mode),
      platform: Map.get(snapshot, :platform),
      destination: Map.get(snapshot, :destination),
      thread: Map.get(snapshot, :thread),
      send_opts: Map.get(snapshot, :send_opts),
      # The launching client's frozen origin (M29 §17.4) — present only for a
      # client-owned surface, where it is also what tells this module there is no
      # framework wire to fall back to.
      client_origin: Map.get(snapshot, :client_origin)
    }
  end

  defp plan_cwd(nil, request), do: request.cwd
  defp plan_cwd(plan, _request), do: plan.cwd

  defp plan_extra_roots(nil), do: []
  defp plan_extra_roots(plan), do: plan.extra_lock_roots

  defp plan_resumable(nil), do: true
  defp plan_resumable(plan), do: plan.resumable

  defp artifacts_dir_for(run_id, artifacts_opts) do
    Path.join(Artifacts.runs_root(artifacts_opts), run_id)
  end

  defp build_run_args(row, plan, request, state) do
    %{
      row: row,
      plan: plan,
      prompt: request.prompt,
      adapter: request.adapter,
      manager: self(),
      repo: state.repo,
      runs_root: Keyword.get(state.artifacts_opts, :runs_root),
      worker: state.worker,
      timeout_minutes: request.timeout_minutes,
      progress: request.progress,
      notice_fn: build_notice_fn(row, state),
      # All three are nil in production, where Run resolves them from the daemon
      # env. A test names its own, since USER is a hard requirement and it would
      # otherwise inherit the host's.
      home: state.home,
      path: state.path,
      user: state.user
    }
  end

  defp build_notice_fn(row, state) do
    delivery_opts = state.delivery_opts
    fn text -> Delivery.notice(row, text, delivery_opts) end
  end

  defp max_duration_ms(request) do
    (request.timeout_minutes || Config.default_timeout_minutes()) * 60_000
  end

  # --- Cancel -------------------------------------------------------------

  # A run that goes through Code is to be stopped by each process it still gets, and
  # has one at once where it has none now.
  defp request_cancel(state, run_id, %{session: session} = run_info) do
    stopping = %{run_info | session: %{session | stop?: true}}
    state = %{state | runs: Map.put(state.runs, run_id, stopping)}
    if run_info.pid, do: cancel_process(state, run_info.pid), else: follow(state, run_id)
  end

  defp request_cancel(state, _run_id, run_info), do: cancel_process(state, run_info.pid)

  defp cancel_process(state, pid) do
    :ok = Run.cancel(pid, :owner)
    state
  end

  # A run this process does not track. Its row is normally terminal, but a
  # run whose terminal write failed was dropped (`after_terminalize_error/5`), as
  # is every active row a failed boot scan leaves behind: the row still reads
  # active and holds its locks and capacity slot. Every live run this
  # process starts is tracked in the same callback that launches it, so such a
  # row has no live Run, and the owner's cancel terminalizes it. The reply comes
  # first (`:ok` means "cancelling", as for a tracked run) because the terminal
  # write runs the inline hand-off, which can outlast the caller's call timeout;
  # it goes through `terminalize_and_notify/4` so the hand-off lease applies. Never
  # a false "already finished", and a ledger read error is returned as itself.
  defp cancel_untracked(run_id, from, state) do
    case Ledger.get(run_id, server: state.repo) do
      {:ok, %{status: status} = row} when status in @active_statuses ->
        GenServer.reply(from, :ok)
        {:noreply, cancel_stranded(row, state)}

      {:ok, _terminal_row} ->
        {:reply, {:error, :already_terminal}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  # The turn of one that goes through Code may be at work all the same.
  defp cancel_stranded(%{rail: "code"} = row, state),
    do: follow(state, row, %{session_args(row, nil, state) | stop?: true})

  defp cancel_stranded(row, state) do
    outcome = with_vendor_config_changes(stranded_cancel_outcome(), row.id, row, state)
    terminalize_and_notify(state, row.id, outcome, nil)
  end

  # --- Terminalization ----------------------------------------------------

  defp finalize_reported(state, run_id, status, fields) do
    case Map.get(state.runs, run_id) do
      nil ->
        log_unknown_report(run_id, state)

      run_info ->
        outcome = reported_outcome(status, fields)
        outcome = with_reported_changes(outcome, fields, run_id, run_info, state)
        terminalize_and_notify(state, run_id, outcome, run_info)
    end
  end

  defp log_unknown_report(run_id, state) do
    Logger.debug(
      "harness terminal report for untracked run #{run_id} ignored (already finalized)"
    )

    state
  end

  defp handle_down(ref, reason, state) do
    case Map.pop(state.run_monitors, ref) do
      {nil, monitors} -> %{state | run_monitors: monitors}
      {run_id, monitors} -> process_ended(run_id, reason, %{state | run_monitors: monitors})
    end
  end

  # One that goes through Code reported first and is dropped by now, or is lost,
  # however its process ended: with the coding tree, that is `:shutdown`.
  defp process_ended(run_id, reason, state) do
    case Map.get(state.runs, run_id) do
      %{session: _} = run_info -> follow_later(state, run_id, run_info, reason)
      _an_adapters when reason in [:normal, :shutdown] -> state
      _an_adapters -> mark_run_crashed(run_id, state)
    end
  end

  defp mark_run_crashed(run_id, state) do
    case Map.get(state.runs, run_id) do
      nil ->
        state

      run_info ->
        outcome = with_vendor_config_changes(crash_outcome(), run_id, run_info, state)
        terminalize_and_notify(state, run_id, outcome, run_info)
    end
  end

  # Every terminal write goes through here. The same guarded UPDATE that writes
  # the status also leases the row to this process's inline first attempt
  # (`@handoff_lease_ms`), so the row is never terminal and due at once. A
  # successful hand-off marks it delivered and a client-owned failure
  # dead-letters it; a failed attempt or a Manager death leaves it pending, and
  # the DeliveryWorker takes it over when the lease ends.
  defp terminalize_and_notify(state, run_id, outcome, run_info) do
    case write_terminal(state, run_id, outcome, run_info) do
      {:written, next} -> next
      {:failed, reason} -> after_terminalize_error(state, run_id, reason, run_info, outcome)
    end
  end

  defp write_terminal(state, run_id, outcome, run_info) do
    fields = Map.put(outcome.ledger_fields, :next_delivery_at, handoff_lease_end(state))

    case Ledger.terminalize(run_id, outcome.status, fields, server: state.repo) do
      {:ok, row} ->
        next = post_terminal(state, run_id, row, outcome, run_info)
        {:written, report_taken(next, run_id, outcome)}

      {:error, :already_terminal} ->
        next = resolve_after_race(state, run_id, run_info)
        {:written, report_taken(next, run_id, outcome)}

      {:error, reason} ->
        {:failed, reason}
    end
  end

  # The home has the end of the run and, with its artifacts, what its turn in Code
  # left, so the machine's copy goes. One that stays is taken at the next start.
  defp report_taken(state, run_id, %{report_kept: true}) do
    case Ledger.report_taken(run_id, server: state.repo) do
      :ok ->
        state

      {:error, reason} ->
        Logger.warning("harness run #{run_id}: its report was not dropped: #{inspect(reason)}")
        state
    end
  end

  defp report_taken(state, _run_id, _outcome), do: state

  defp handoff_lease_end(state) do
    DateTime.add(state.now_fn.(), @handoff_lease_ms, :millisecond)
  end

  # The machine may say otherwise by then, as where the turn was at work still.
  defp after_terminalize_error(state, run_id, reason, %{session: _} = run_info, _outcome)
       when run_info.processes > 0,
       do: follow_later(state, run_id, run_info, reason)

  # The run is dropped, and the repair writes its outcome again.
  defp after_terminalize_error(state, run_id, reason, run_info, outcome) do
    Logger.error("harness run #{run_id} terminalize failed: #{inspect(reason)}; trying again")
    state |> drop_run(run_id, run_info) |> repair(%{run_id => {outcome, reason}})
  end

  # The sign-in mark (M98 D10) is written after the hand-off, outside the
  # hand-off lease, so the lease's budget is unchanged.
  defp post_terminal(state, run_id, row, outcome, run_info) do
    emit_terminal_telemetry(row, outcome)
    MemoryWriteback.write(row, outcome.result_text, repo: state.repo)
    hand_off_outcome(row, outcome, state)
    SignIn.record_outcome(row, state.sign_in_opts)
    drop_run(state, run_id, run_info)
  end

  defp emit_terminal_telemetry(row, %{error_class: nil, result_text: result_text}) do
    Telemetry.run_complete(row, result_text)
  end

  defp emit_terminal_telemetry(row, %{error_class: error_class}) do
    Telemetry.run_error(row, error_class)
  end

  # A run whose terminal race the crash path already won: drop it — never
  # re-deliver and never re-continue (the winning path already handed the
  # outcome off).
  defp resolve_after_race(state, run_id, run_info) do
    drop_run(state, run_id, run_info)
  end

  # The terminal outcome hand-off (§23.2), made while the terminal write's lease
  # keeps the DeliveryWorker off the row. A chat-origin run inside the chain cap
  # re-enters its conversation: on a CONFIRMED dispatch (the dispatcher answered
  # `:ok`) the row is marked `delivered` (the agent's turn IS the notification —
  # no text push, and no double-notify while the lease holds; a lease lapsed by a
  # sleep or clock jump lets the worker's text land beside the turn). Any other
  # answer leaves the row `pending`, and the DeliveryWorker delivers the text
  # once the lease ends. That includes a dispatch the gateway accepted but the
  # Manager could not confirm (a watchdog expiry after the ingest, or a Manager
  # death after it), so the owner can hear that outcome twice: notification is
  # at-least-once, execution at-most-once (§23.2). Everything else —
  # scheduled/cron origins, a depth-capped chain, a host with no dispatcher
  # configured — takes the plain inline delivery attempt of §9.1.
  #
  # A CLIENT-OWNED origin (M29 §17.6(d)) has no text path at all, so both "else"
  # arms above become a named dead-letter instead of a delivery the platform
  # cannot make.
  defp hand_off_outcome(row, outcome, state) do
    case continuation_dispatcher(row, state) do
      {:ok, dispatcher} -> continue_or_pend(row, outcome, dispatcher, state)
      {:none, reason} -> no_continuation(row, reason, state)
    end
  end

  defp continuation_dispatcher(row, state) do
    if Continuation.continuable?(row) do
      dispatcher_or_disabled(state)
    else
      {:none, not_continuable_reason(row)}
    end
  end

  defp dispatcher_or_disabled(state) do
    case DeliveryContinuation.dispatcher(state.continuation_opts) do
      {:ok, dispatcher} -> {:ok, dispatcher}
      :none -> {:none, :continuation_disabled}
    end
  end

  # The non-continuation causes, named apart (M29 §17.6(d)) because the operator's
  # next move differs for each: an owner halt is already known to whoever issued
  # it, a depth cap is the chain's designed stop, and a scheduled origin never had
  # a conversation to re-enter.
  defp not_continuable_reason(%{status: "cancelled"}), do: :owner_halt

  defp not_continuable_reason(row) do
    if Continuation.depth_capped?(row), do: :depth_capped, else: :not_continuable
  end

  defp continue_or_pend(row, outcome, dispatcher, state) do
    case Continuation.dispatch(dispatcher, row, outcome.result_text) do
      :ok -> mark_continued(row, state)
      {:error, reason} -> continuation_failed(row, reason, state)
    end
  end

  defp mark_continued(row, state) do
    Logger.info(
      "harness run #{row.id} continued into its conversation " <>
        "(depth #{Continuation.next_depth(row)}); no text delivery"
    )

    mark_delivered(row, state)
  end

  # A dispatch failure on a client-owned surface is TERMINAL here (M29 §17.6(d)
  # branch 1). Leaving the row `pending` would lose the real reason: the worker
  # has no wire for this platform, so it can only dead-letter the row as
  # `:handoff_unrecorded`, and the operator would never learn of a forgotten
  # credential they fix by reconnecting.
  defp continuation_failed(row, reason, state) do
    if Delivery.client_owned?(row) do
      dead_letter(row, reason, state)
    else
      log_continuation_failed(row, reason)
    end
  end

  # Left `pending` on purpose: the durable outbox is the at-least-once path, so
  # the DeliveryWorker delivers the outcome as text once the hand-off lease ends.
  defp log_continuation_failed(row, reason) do
    Logger.warning(
      "harness continuation dispatch failed for #{row.id}: #{inspect(reason)}; " <>
        "delivery left pending for the worker"
    )

    :ok
  end

  # Everything `continuable?/1` rejects. On a framework-delivered channel that is
  # the plain durable text push of §9.1. On a client-owned one there is no text
  # path to take (§17.6(d)), so the row dead-letters with the cause NAMED — four
  # causes, four names, because one of them is fixed by reconnecting a client and
  # the operator cannot act on a word that covers all four.
  defp no_continuation(row, reason, state) do
    if Delivery.client_owned?(row) do
      dead_letter(row, reason, state)
    else
      deliver_and_mark(row, state)
    end
  end

  # The operator reads `list_coding_runs`, not the log, so the name goes on the
  # row (`last_delivery_error`) as well as into the warning.
  defp dead_letter(row, reason, state) do
    Logger.warning(
      "harness run #{row.id} dead-lettered: #{inspect(reason)}; " <>
        "this origin is owned by a client and has no framework delivery path"
    )

    fields = %{delivery_status: "dead_letter", last_delivery_error: bounded_error(reason)}

    case Ledger.mark_delivery(row.id, fields, server: state.repo) do
      {:ok, _row} ->
        :ok

      {:error, mark_error} ->
        Logger.warning("harness dead-letter write failed for #{row.id}: #{inspect(mark_error)}")
    end
  end

  # Same ceiling the DeliveryWorker applies to its own `last_delivery_error`, so a
  # dispatch reason carrying a large term cannot bloat the ledger row.
  defp bounded_error(reason), do: reason |> inspect() |> String.slice(0, @delivery_error_max)

  defp deliver_and_mark(row, state) do
    case Delivery.deliver(row, state.delivery_opts) do
      {:ok, _sent_or_skipped} -> mark_delivered(row, state)
      {:error, reason} -> log_delivery_failed(row, reason)
    end
  end

  defp mark_delivered(row, state) do
    fields = %{delivery_status: "delivered", delivered_at: state.now_fn.()}

    case Ledger.mark_delivery(row.id, fields, server: state.repo) do
      {:ok, _row} ->
        :ok

      {:error, reason} ->
        Logger.warning("harness mark-delivered failed for #{row.id}: #{inspect(reason)}")
    end
  end

  defp log_delivery_failed(row, reason) do
    Logger.warning("harness inline delivery failed for #{row.id}: #{inspect(reason)}")
    :ok
  end

  defp drop_run(state, run_id, nil) do
    %{state | runs: Map.delete(state.runs, run_id)}
  end

  defp drop_run(state, run_id, run_info) do
    %{
      state
      | runs: Map.delete(state.runs, run_id),
        run_monitors: Map.delete(state.run_monitors, run_info.ref)
    }
  end

  # --- Outcomes -----------------------------------------------------------

  defp reported_outcome(status, fields) do
    %{
      status: status,
      ledger_fields: reported_ledger_fields(fields),
      result_text: Map.get(fields, :result_text),
      error_class: reported_error_class(status, fields),
      report_kept: Map.get(fields, :report_kept, false)
    }
  end

  defp reported_ledger_fields(fields) do
    %{
      reason: Map.get(fields, :reason),
      exit_code: Map.get(fields, :exit_code),
      framing_errors: Map.get(fields, :framing_errors),
      diagnostics_tail: join_diagnostics(Map.get(fields, :diagnostics_tail)),
      vendor_session_id: Map.get(fields, :vendor_session_id),
      artifact_truncated: Map.get(fields, :artifact_truncated),
      usage: Map.get(fields, :usage)
    }
    |> reject_nil()
  end

  defp reported_error_class("completed", _fields), do: nil
  defp reported_error_class(status, fields), do: Map.get(fields, :reason) || status

  defp crash_outcome do
    %{
      status: "failed",
      ledger_fields: %{reason: "run_crashed"},
      result_text: nil,
      error_class: "run_crashed"
    }
  end

  defp interrupted_outcome do
    %{status: "interrupted", ledger_fields: %{}, result_text: nil, error_class: "interrupted"}
  end

  # GAP3-1: re-fingerprints the directories a run's admission persisted a
  # fingerprint of. A change rides the terminal write, so every notice
  # composed from the row (inline, retried or continued) names it. `source` is
  # the tracked run info or, for a run with no live process, its row; a row
  # admitted before the tripwire carries no fingerprint. What the owner
  # took meanwhile is no change of the run's; where the store cannot say, the
  # whole difference is one, which asks them once more.
  defp with_vendor_config_changes(outcome, id, %{vendor_config: start}, state)
       when is_map(start) do
    changes =
      case Ledger.vendor_config_changes(id, start, server: state.repo) do
        {:ok, changes} ->
          changes

        {:error, reason} ->
          Logger.warning(
            "harness run #{id}: its settings check could not be read (#{inspect(reason)}); " <>
              "its startup files are compared with those it started on"
          )

          VendorConfig.changes(start)
      end

    changed(outcome, changes)
  end

  defp with_vendor_config_changes(outcome, _id, _source, _state), do: outcome

  # A run that went through Code was compared as its turn ended, and says what is
  # on the machine's record of it.
  defp with_reported_changes(outcome, %{vendor_config_changes: changes}, _id, _info, _state),
    do: changed(outcome, changes)

  defp with_reported_changes(outcome, _fields, id, run_info, state),
    do: with_vendor_config_changes(outcome, id, run_info, state)

  defp changed(outcome, changes) when changes == %{}, do: outcome

  defp changed(outcome, changes),
    do: put_in(outcome, [:ledger_fields, :vendor_config_changes], changes)

  # The owner's cancel of a row with no live Run records the owner's intent
  # (§12.1): `cancelled`, not reconciliation's `interrupted`, which a chat origin
  # would continue, inviting the agent to relaunch the work the owner stopped.
  defp stranded_cancel_outcome do
    %{status: "cancelled", ledger_fields: %{}, result_text: nil, error_class: "cancelled"}
  end

  # The consent block carries the approve-coding-agents guidance in its
  # diagnostics tail so the delivered message tells the owner how to unblock
  # (design §22) — the wording lives in `Consent`, the single source.
  defp block_outcome(:consent_required) do
    %{
      status: "blocked",
      ledger_fields: %{reason: "consent_required", diagnostics_tail: Consent.scheduled_guidance()},
      result_text: nil,
      error_class: "consent_required"
    }
  end

  # The same sentence the attended refusal gives, naming the files and both ways
  # to clear them, so the owner of a scheduled job hears how to unblock it.
  defp block_outcome({:vendor_config_changed, change}) do
    %{
      status: "blocked",
      ledger_fields: %{
        reason: "vendor_config_changed",
        diagnostics_tail: VendorConfig.guidance(change)
      },
      result_text: nil,
      error_class: "vendor_config_changed"
    }
  end

  defp block_outcome(reason) do
    class = block_reason_string(reason)
    %{status: "blocked", ledger_fields: %{reason: class}, result_text: nil, error_class: class}
  end

  defp block_reason_string(:cli_unavailable), do: "cli_unavailable"
  defp block_reason_string({:artifact_quota, _detail}), do: "artifact_quota"
  defp block_reason_string(:workspace_denied), do: "workspace_denied"

  defp join_diagnostics([]), do: nil
  defp join_diagnostics(lines) when is_list(lines), do: Enum.join(lines, "\n")
  defp join_diagnostics(other), do: other

  defp reject_nil(map) do
    Enum.reduce(map, %{}, fn
      {_key, nil}, acc -> acc
      {key, value}, acc -> Map.put(acc, key, value)
    end)
  end

  # --- Repair while running -----------------------------------------------

  # Every admission goes through here. A failed one may have left a claim
  # the home never published (a store that answered too late), so the
  # repair looks for one.
  defp admit(attrs, state) do
    case Ledger.admit(attrs, server: state.repo) do
      {:ok, row} -> {{:ok, row}, state}
      {:error, reason} -> {{:error, reason}, repair(state, %{})}
    end
  end

  # `unwritten` maps a run id to its outcome and the write's last error, or to
  # `:follow` and why a run that goes through Code has no process.
  defp repair(%{repair: nil} = state, unwritten),
    do: arm_repair(%{state | repair: %{attempt: 0, unwritten: unwritten}})

  defp repair(%{repair: repair} = state, unwritten),
    do: %{state | repair: %{repair | unwritten: Map.merge(repair.unwritten, unwritten)}}

  defp arm_repair(%{repair: repair} = state) do
    token = make_ref()
    wait = Enum.at(state.repair_waits_ms, repair.attempt)

    timer =
      if state.timer_enabled?, do: Process.send_after(self(), {:harness_repair, token}, wait)

    %{
      state
      | repair: Map.merge(repair, %{attempt: repair.attempt + 1, token: token, timer: timer})
    }
  end

  defp repair_pass(%{repair: repair} = state) do
    pending = Ledger.recover_pending(server: state.repo)
    retrying = %{state | repair: %{repair | unwritten: %{}}}
    state = Enum.reduce(repair.unwritten, retrying, &write_again/2)
    repaired(state, pending)
  end

  defp write_again({run_id, {:follow, _reason}}, state) do
    case Map.get(state.runs, run_id) do
      %{pid: nil} -> follow(state, run_id)
      _cancelled_meanwhile -> state
    end
  end

  defp write_again({run_id, {outcome, _reason}}, state) do
    case write_terminal(state, run_id, outcome, nil) do
      {:written, next} -> next
      {:failed, reason} -> put_in(state.repair.unwritten[run_id], {outcome, reason})
    end
  end

  defp repaired(%{repair: %{unwritten: unwritten} = repair} = state, :ok)
       when map_size(unwritten) == 0 do
    if repair.attempt > 1, do: Logger.info("harness: repaired after #{repair.attempt} tries")
    %{state | repair: nil}
  end

  defp repaired(%{repair: %{attempt: attempt} = repair} = state, pending) do
    left = %{
      pending: pending,
      unwritten: Map.new(repair.unwritten, fn {id, {_, r}} -> {id, r} end)
    }

    cond do
      attempt == length(state.repair_waits_ms) ->
        Logger.error(
          "harness: gave up repairing after #{attempt} tries (#{inspect(left)}); " <>
            "the next start reconciles what is left"
        )

        %{state | repair: nil}

      attempt == 1 ->
        Logger.warning("harness: could not repair yet (#{inspect(left)}); trying again")
        arm_repair(state)

      true ->
        arm_repair(state)
    end
  end

  # --- Reconciliation + GC ------------------------------------------------

  defp reconcile(state) do
    opts = [server: state.repo]

    state =
      case Ledger.recover_pending(opts) do
        :ok -> state
        {:error, reason} -> repair(log_reconcile_scan_error({:pending, reason}, state), %{})
      end

    case Ledger.active_runs(opts) do
      {:ok, []} ->
        state

      # Terminalizing an interrupted run can fence its group after executor
      # boot; the store checks that fence on its own (`Coding.Store.Recovery`).
      {:ok, rows} ->
        Enum.reduce(rows, state, &reconcile_row/2)

      {:error, reason} ->
        log_reconcile_scan_error(reason, state)
    end
  end

  # The outcome of each of these is the home's already, and stays as it is. Only
  # what its turn left may be missing here, and is dropped there once it is not.
  defp follow_untaken(state) do
    case Ledger.untaken(server: state.repo) do
      {:ok, ids} -> Enum.reduce(ids, state, &follow_untaken/2)
      # No coding agent can run on this computer.
      {:error, :no_coding_agent} -> state
      {:error, reason} -> log_reconcile_scan_error({:untaken, reason}, state)
    end
  end

  defp follow_untaken(run_id, state) when is_map_key(state.runs, run_id), do: state

  defp follow_untaken(run_id, state) do
    case Ledger.get(run_id, server: state.repo) do
      {:ok, row} -> follow(state, row, session_args(row, nil, state))
      {:error, reason} -> log_reconcile_scan_error({:untaken, run_id, reason}, state)
    end
  end

  # Nothing is known yet of how one that went through Code stands: its process
  # asks the machine, whose record of a turn that was lost is made by then
  # (`Harness.MachineStore`).
  defp reconcile_row(%{rail: "code"} = row, state),
    do: follow(state, row, session_args(row, nil, state))

  # No run of an earlier start is still tracked, so every active row ends here,
  # whichever tool and engine wrote it.
  defp reconcile_row(row, state) do
    outcome = with_vendor_config_changes(interrupted_outcome(), row.id, row, state)
    terminalize_and_notify(state, row.id, outcome, nil)
  end

  defp log_reconcile_scan_error(reason, state) do
    Logger.warning("harness boot reconciliation scan failed: #{inspect(reason)}")
    state
  end

  defp run_gc(state) do
    _ = Artifacts.gc(state.now_fn.(), state.artifacts_opts)
    state
  end

  # A sign-in mark whose agent's sign-in file changed while the engine was
  # down (the owner signed in again) is deleted (M98 D10).
  defp check_sign_ins(state) do
    :ok = SignIn.check_all(state.sign_in_opts)
    state
  end

  defp arm_gc_timer(%{timer_enabled?: false} = state), do: state

  defp arm_gc_timer(state) do
    cancel_timer(state.gc_timer)
    %{state | gc_timer: Process.send_after(self(), :harness_gc, state.gc_interval_ms)}
  end

  # --- State --------------------------------------------------------------

  defp normalize_request(request) do
    %{
      vendor: Map.fetch!(request, :vendor),
      adapter: Map.get(request, :adapter),
      # The one place that asks which way a run goes.
      rail: if(Map.get(request, :adapter), do: "local", else: "code"),
      prompt: Map.fetch!(request, :prompt),
      cwd: Map.fetch!(request, :cwd),
      ctx: Map.get(request, :ctx, %{}),
      params: Map.get(request, :params, %{}),
      snapshot: Map.fetch!(request, :snapshot),
      origin_session_id: Map.fetch!(request, :origin_session_id),
      # Normalize the optional deadline once here (nil ⇒ the config default), so
      # neither the telemetry nor the Run's `timeout_minutes * 60_000` ever sees a
      # present-but-nil key.
      timeout_minutes: Map.get(request, :timeout_minutes) || Config.default_timeout_minutes(),
      progress: Map.get(request, :progress, :quiet),
      continuation_depth: Map.get(request, :continuation_depth, 0),
      continued_from_run_id: Map.get(request, :continued_from_run_id),
      sole_continuation: Map.get(request, :sole_continuation, false),
      elsewhere: Map.get(request, :elsewhere, %{})
    }
  end

  defp build_state(opts) do
    %{
      repo: Keyword.get(opts, :repo, Repo),
      run_supervisor: Keyword.get(opts, :run_supervisor, RunSupervisor),
      worker: Keyword.get(opts, :worker, WorkerManager),
      artifacts_opts: Keyword.get(opts, :artifacts_opts, []),
      delivery_opts: Keyword.get(opts, :delivery_opts, []),
      # Completion-continuation seam (§23.2): the channels-side dispatcher module,
      # injected per-instance by tests and resolved from app env otherwise (the
      # `Delivery.ChannelSend` adapter precedent).
      continuation_opts: [dispatcher: Keyword.get(opts, :continuation_dispatcher)],
      # Who gives out the tokens for the answers to a run's requests, as the app env
      # names it, or a test.
      request_confirmations:
        Keyword.get_lazy(opts, :request_confirmations, fn ->
          Application.get_env(:fermix_core, :harness_request_confirmations)
        end),
      # What Code is asked with (`Coding.Home.Runs`), and a test's own waits for it.
      code_opts: Keyword.merge([repo: Keyword.get(opts, :repo, Repo)], opts[:code] || []),
      code_waits_ms: Keyword.get(opts, :code_waits_ms),
      repair_waits_ms: Keyword.get(opts, :repair_waits_ms, @repair_waits),
      timer_enabled?: Keyword.get(opts, :timer_enabled, true),
      gc_interval_ms: Keyword.get(opts, :gc_interval_ms, @default_gc_interval_ms),
      now_fn: Keyword.get(opts, :now_fn, &DateTime.utc_now/0),
      home: Keyword.get(opts, :home),
      path: Keyword.get(opts, :path),
      user: Keyword.get(opts, :user),
      # `Harness.SignIn`'s options: this machine's coding store and the agents'
      # sign-in files (tests inject their own).
      sign_in_opts: Keyword.get(opts, :sign_in, []),
      runs: %{},
      run_monitors: %{},
      repair: nil,
      gc_timer: nil
    }
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer)
end
