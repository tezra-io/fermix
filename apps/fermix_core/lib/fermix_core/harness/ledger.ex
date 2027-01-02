defmodule FermixCore.Harness.Ledger do
  @moduledoc """
  Coordinates one-shot work. The machine owns admission, native session
  identity and the outcome. The primary keeps the route, continuation and
  delivery projection. Neither side needs the user's prompt for recovery.

  A run id is `"hr_"` followed by 12 lowercase hex characters (6 random bytes).
  Uniqueness is by the table's primary key; a caller may pin an id in `attrs`
  (reconciliation, tests) and the ledger keeps it.
  """

  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Home.Cutover
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.Harness.Config
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Harness.Workspace
  alias FermixCore.Memory.Repo

  @id_prefix "hr_"
  @id_bytes 6

  # A run enters the ledger active (holding its locks + capacity) and leaves
  # terminal (releasing them). These two classes bound the status transitions
  # this public face accepts, so a caller can never admit an already-terminal
  # run nor "terminalize" a run to another active status (which would leave it
  # holding locks with completed_at set — §12.1).
  @admit_statuses ~w(starting)
  @terminal_statuses ~w(completed failed blocked cancelled interrupted)

  @doc """
  Generates a fresh run id: `"hr_"` + 12 lowercase hex characters.
  """
  @spec generate_id() :: String.t()
  def generate_id do
    @id_prefix <> Base.encode16(:crypto.strong_rand_bytes(@id_bytes), case: :lower)
  end

  @doc """
  Atomically admits a run, assigning a fresh id when `attrs` has none.

  A run starts under the name of a harness there is (`Coding.Harnesses`), so any other is
  refused before it claims anything: `{:error, {:unknown_harness, name}}`. The reads here
  ask no such question: a row keeps the name it was stored with.

  Reads `Config.max_active/0` and passes it to the machine’s `BEGIN IMMEDIATE`
  admission. Returns `{:error, :max_active}` at capacity or
  `{:error, {:workspace_locked, root}}` when another active run already holds a
  lock root. A Code session at work there holds none.
  """
  @spec admit(map(), keyword()) ::
          {:ok, map()}
          | {:error,
             :max_active
             | {:unknown_harness, term()}
             | {:workspace_locked, String.t()}
             | {:invalid_admit_status, term()}
             | term()}
  def admit(attrs, opts \\ []) when is_map(attrs) and is_list(opts) do
    with :ok <- ensure_known_harness(attrs.vendor),
         :ok <- ensure_admit_status(attrs),
         {:ok, roots} <- Workspace.physical_roots(attrs.lock_roots),
         {:ok, context} <- Cutover.ensure(opts),
         :ok <- reviewed(roots, scope(context)) do
      run = Map.put_new_lazy(attrs, :id, &generate_id/0)
      claim = OneShot.claim(run, context.home, Config.max_active())
      reserve(context, run, %{claim | roots: roots}, opts)
    end
  end

  # A changed startup file nobody reviewed refuses the run: what a turn left in
  # one of the roots, or what a Code turn at work there has made of it so far.
  defp reviewed(roots, s) do
    Enum.reduce_while(roots, :ok, fn root, :ok ->
      case ConfigReview.before_launch(s, root) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp reserve(context, run, claim, opts) do
    with {:ok, :claimed} <- Repo.coding({:claim_run, context, claim}, opts) do
      case machine(context, {:start, run, claim}) do
        {:ok, :reserved} -> publish(context, run, opts)
        {:error, {:store_unavailable, _}} = unknown -> unknown
        {:error, reason} -> reject(run.id, reason, opts)
      end
    end
  end

  defp publish(context, run, opts) do
    case Repo.admit_harness_run(run, context.executor_id, opts) do
      {:ok, row} ->
        {:ok, row}

      {:error, reason} ->
        with {:ok, _} <- machine(context, {:finish, run.id, "blocked", "admission_failed"}) do
          reject(run.id, reason, opts)
        end
    end
  end

  defp reject(id, reason, opts) do
    with {:ok, :rejected} <- Repo.coding({:reject_run, id}, opts), do: {:error, reason}
  end

  @doc """
  Before the Manager accepts work, close unacknowledged one-shot admissions.
  Pending means the home transaction that permits dispatch never committed.
  A published run is absent from this query and follows normal recovery.
  """
  @spec recover_pending(keyword()) :: :ok | {:error, term()}
  def recover_pending(opts) when is_list(opts) do
    case Repo.coding(:pending_run_count, opts) do
      {:ok, 0} ->
        :ok

      {:ok, count} ->
        with {:ok, context} <- Cutover.ensure(opts), do: recover_rows(count, context, opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Successful rows leave the pending set. Bound the scan by its initial
  # size, and leave claims owned by other computers with those computers.
  defp recover_rows(0, _, _), do: :ok

  defp recover_rows(remaining, context, opts) do
    with {:ok, rows} <-
           Repo.coding({:pending_runs, context.executor_id, min(remaining, 128)}, opts),
         :ok <- Enum.reduce_while(rows, :ok, fn [id], :ok -> recover_row(id, context, opts) end) do
      if rows == [], do: :ok, else: recover_rows(remaining - length(rows), context, opts)
    end
  end

  defp recover_row(id, context, opts) do
    case machine(context, {:finish, id, "blocked", "not_dispatched"}) do
      {:ok, {:recorded, "blocked"}} -> discard_pending(id, opts)
      {:error, :not_found} -> discard_pending(id, opts)
      {:error, reason} -> {:halt, {:error, reason}}
      {:ok, _other} -> {:halt, {:error, :unexpected_outcome}}
    end
  end

  defp discard_pending(id, opts) do
    case Repo.coding({:reject_run, id}, opts) do
      {:ok, :rejected} -> {:cont, :ok}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  @spec lease(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def lease(run_id, opts) when is_binary(run_id) and is_list(opts) do
    with {:ok, context} <- Cutover.for_run(run_id, opts) do
      {:ok, Map.merge(context, %{holder: run_id, generation: run_id})}
    end
  end

  @doc "Resolve the original chat or scheduled job's own thread before constructing vendor arguments."
  @spec resolve_resume(map(), String.t() | :latest, keyword()) ::
          {:ok, String.t() | :latest} | {:error, term()}
  def resolve_resume(attrs, ref, opts \\ [])
      when is_map(attrs) and (is_binary(ref) or ref == :latest) and is_list(opts) do
    with {:ok, context} <- Cutover.ensure(opts), do: machine(context, {:resume, attrs, ref})
  end

  @doc """
  The session in Code a follow-up run of `attrs` goes on in: the one in which its lineage's
  last run there was completed, or the one by the harness's own ID `ref`. Whether the run may
  go on there is Code's to say as it starts.
  """
  @spec session_of(map(), String.t() | :latest, keyword()) ::
          {:ok, %{task_id: String.t(), native_id: String.t() | nil}} | {:error, term()}
  def session_of(attrs, ref, opts \\ [])
      when is_map(attrs) and (is_binary(ref) or ref == :latest) and is_list(opts) do
    with {:ok, context} <- Cutover.ensure(opts), do: machine(context, {:session_of, attrs, ref})
  end

  defp machine(context, op),
    do: MachineStore.operation({:one_shot, context.executor_id, op}, server: context.store)

  @doc """
  How run `id` stands or ended, by the record of the computer that works on it, with the
  session and the turn that are its work in Code, if it has one, and what that turn left for
  the home (`Coding.Store.OneShot`).
  """
  @spec record(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def record(id, opts \\ []) when is_binary(id) and is_list(opts) do
    with {:ok, context} <- Cutover.for_run(id, opts), do: machine(context, {:read, id})
  end

  @doc """
  Turn `turn` of session `task` is the work of run `id`, which is at work from now on. Its row
  has when the home first heard of that, as an adapter's run has its first event. One that ended
  there stays as it is.
  """
  @spec began(String.t(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def began(id, task, turn, opts \\ [])
      when is_binary(id) and is_binary(task) and is_binary(turn) and is_list(opts) do
    with {:ok, row} <- mark_running(id, opts),
         {:ok, _row} <- first_heard(row, opts),
         {:ok, :recorded} <- Repo.coding({:run_turn, id, task, turn}, opts),
         do: :ok
  end

  defp first_heard(%{status: "running", first_event_at: nil, id: id}, opts),
    do: record_progress(id, %{first_event_at: DateTime.utc_now()}, opts)

  defp first_heard(row, _opts), do: {:ok, row}

  @doc """
  Has the computer that works on run `id` end it, if it has not ended and no turn of its is at
  work there, which is `{:error, :turn_open}`. Asked again, or for a run that ended, it is the
  same end. `start` is what the run's startup files held at admission: where nobody has compared
  them yet, what it changed waits for the owner from now on.
  """
  @spec settle(String.t(), {String.t(), String.t() | nil}, map() | nil, keyword()) ::
          :ok | {:error, term()}
  def settle(id, {status, reason}, start, opts \\ [])
      when is_binary(id) and status in @terminal_statuses and is_list(opts) do
    with {:ok, context} <- Cutover.for_run(id, opts),
         {:ok, changes} <- uncompared(context, id, start || %{}),
         {:ok, {:recorded, _how}} <- machine(context, {:finish, id, status, reason, changes}),
         do: moved(context, changes)
  end

  # Nil where the run watches nothing, or what it changed is on the record.
  defp uncompared(context, id, start) do
    with {:ok, held} when held != %{} <- ConfigReview.held(context.store, id),
         {:ok, known} <- known(start, held) do
      changes = VendorConfig.changes(known)
      {:ok, if(changes != %{}, do: changes)}
    else
      {:ok, _nothing} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  What run `id`, which the computer that worked on it has ended, changed in the startup files it
  watched (`start`, its row's) and nobody has reviewed yet.
  """
  @spec left_changes(String.t(), map() | nil, keyword()) ::
          {:ok, VendorConfig.changes()} | {:error, term()}
  def left_changes(id, start, opts \\ []) when is_binary(id) and is_list(opts) do
    with {:ok, context} <- Cutover.for_run(id, opts),
         {:ok, left} <- config(context, {:left, id}),
         {:ok, known} <- known(Map.new(start || %{}, fn {dir, _} -> {dir, %{}} end), left),
         do: {:ok, Map.reject(known, fn {_dir, files} -> files == %{} end)}
  end

  @doc "The home has what run `id` left for it, so the computer that worked on it drops its copy."
  @spec report_taken(String.t(), keyword()) :: :ok | {:error, term()}
  def report_taken(id, opts \\ []) when is_binary(id) and is_list(opts) do
    with {:ok, context} <- Cutover.for_run(id, opts),
         {:ok, :taken} <- machine(context, {:report_taken, id}),
         do: :ok
  end

  @doc "The runs of this computer that left something the home has not taken, at most 128."
  @spec untaken(keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def untaken(opts \\ []) when is_list(opts) do
    with {:ok, store} <- Repo.coding(:store, opts),
         {:ok, id} <- MachineStore.operation(:executor_id, server: store),
         do: machine(%{store: store, executor_id: id}, :untaken)
  end

  @doc """
  Terminalizes a run, releasing its workspace locks. `fields` carries the
  terminal columns (`reason`, `exit_code`, `usage`, `diagnostics_tail`, …);
  `completed_at` is set automatically unless provided. The Manager also passes
  `next_delivery_at`, its hand-off lease, so the terminal status and the lease
  land in the same guarded UPDATE and the row is never due before the Manager's
  inline delivery attempt has had its chance.
  """
  @spec terminalize(String.t(), String.t(), map(), keyword()) ::
          {:ok, map()}
          | {:error,
             :already_terminal | :not_found | {:invalid_terminal_status, String.t()} | term()}
  def terminalize(id, status, fields \\ %{}, opts \\ [])
      when is_binary(id) and is_binary(status) and is_map(fields) and is_list(opts) do
    if status in @terminal_statuses do
      with {:ok, context} <- Cutover.for_run(id, opts),
           {:ok, {:recorded, actual}} <-
             machine(
               context,
               {:finish, id, status, fields[:reason], fields[:vendor_config_changes]}
             ),
           :ok <- moved(context, fields[:vendor_config_changes]) do
        recorded = outcome_fields(status, actual, fields)
        Repo.terminalize_harness_run(id, actual, recorded, opts)
      end
    else
      {:error, {:invalid_terminal_status, status}}
    end
  end

  @doc """
  What a run that ends changed in the startup files it watched (`start`, its
  row's): from what they held at admission, or from what the owner has taken
  there since, in a Code session or its settings review.
  """
  @spec vendor_config_changes(String.t(), VendorConfig.fingerprint(), keyword()) ::
          {:ok, VendorConfig.changes()} | {:error, term()}
  def vendor_config_changes(id, start, opts \\ [])
      when is_binary(id) and is_map(start) and is_list(opts) do
    with {:ok, context} <- Cutover.for_run(id, opts),
         {:ok, held} <- ConfigReview.held(context.store, id),
         {:ok, known} <- known(start, held),
         do: {:ok, VendorConfig.changes(known)}
  end

  # The run's checks name its directories as this computer does, its row as the
  # run did, which is what the row's change and its notice go by.
  defp known(start, held) do
    Enum.reduce_while(start, {:ok, %{}}, fn {dir, files}, {:ok, known} ->
      case Workspace.physical_roots([dir]) do
        {:ok, [physical]} -> {:cont, {:ok, Map.put(known, dir, Map.get(held, physical, files))}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp outcome_fields(status, status, fields), do: fields
  defp outcome_fields(_requested, _durable, _fields), do: %{}

  @spec get(String.t(), keyword()) :: {:ok, map()} | {:error, :not_found | term()}
  def get(id, opts \\ []) when is_binary(id) and is_list(opts) do
    Repo.get_harness_run(id, opts)
  end

  @doc """
  The runs that continued `parent_id`: launched by its follow-up turn, which the
  admit records beside each child's row (`continued_from_run_id`).
  """
  @spec children(String.t(), keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def children(parent_id, opts \\ []) when is_binary(parent_id) and is_list(opts) do
    Repo.harness_run_children(parent_id, opts)
  end

  @spec list(map(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list(filters \\ %{}, opts \\ []) when is_map(filters) and is_list(opts) do
    Repo.list_harness_runs(filters, opts)
  end

  @spec active_runs(keyword()) :: {:ok, [map()]} | {:error, term()}
  def active_runs(opts \\ []) when is_list(opts) do
    Repo.active_harness_runs(opts)
  end

  @spec pending_deliveries(DateTime.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def pending_deliveries(%DateTime{} = now, opts \\ []) when is_list(opts) do
    Repo.pending_harness_deliveries(now, opts)
  end

  @doc """
  Every run whose change to auto-executing vendor config (`Harness.VendorConfig`)
  is recorded and not yet resolved — the rows the next admission checks.
  """
  @spec unresolved_vendor_config(keyword()) :: {:ok, [map()]} | {:error, term()}
  def unresolved_vendor_config(opts \\ []) when is_list(opts) do
    # The home row supplies the chat notification. Code can already have
    # reviewed the same change on this executor. Never infer acceptance
    # from a missing machine row or another computer's copy.
    with {:ok, [_ | _] = rows} <- Repo.unresolved_harness_vendor_config(opts),
         {:ok, ctx} <- Cutover.ensure(opts),
         {:ok, done} <- config(ctx, {:resolved_runs, Enum.map(rows, & &1.id)}) do
      {:ok, Enum.reject(rows, &MapSet.member?(done, &1.id))}
    end
  end

  @doc """
  Marks a run's vendor-config change resolved: the owner acknowledged it through
  `/confirm`, or admission found every file reverted or committed.
  """
  @spec clear_vendor_config(String.t(), keyword()) ::
          {:ok, map()} | {:error, :not_found | term()}
  def clear_vendor_config(id, opts \\ []) when is_binary(id) and is_list(opts) do
    decision = Keyword.get(opts, :resolution, :accepted)

    with {:ok, run} <- get(id, opts),
         {:ok, ctx} <- Cutover.ensure(opts),
         {:ok, resolved} <- config(ctx, {:resolve_run, id, decision}),
         :ok <- if(resolved > 0, do: moved(ctx, run.vendor_config_changes), else: :ok) do
      Repo.update_harness_run(id, %{vendor_config_cleared_at: DateTime.utc_now()}, opts)
    end
  end

  defp config(ctx, op), do: MachineStore.operation({:config_review, op}, server: ctx.store)

  # Code's list of every session there says whether a run's change waits for the owner.
  defp moved(ctx, changes), do: ConfigReview.moved(scope(ctx), Map.keys(changes || %{}))

  # The home's own work on its computer, as Code there takes it. It names no owner.
  defp scope(ctx), do: Map.put(ctx, :opts, [])

  @doc """
  Records the vendor session id once the harness reports it (resume handle).
  """
  @spec record_session(String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, :not_found | term()}
  def record_session(id, vendor_session_id, opts \\ [])
      when is_binary(id) and is_binary(vendor_session_id) and is_list(opts) do
    with {:ok, context} <- Cutover.for_run(id, opts),
         {:ok, :recorded} <- machine(context, {:session, id, vendor_session_id}) do
      Repo.update_harness_run(id, %{vendor_session_id: vendor_session_id}, opts)
    end
  end

  @doc """
  Flips a local run from `starting` to `running` on its first stream event (a
  guarded transition — a terminal or already-`running` row is left untouched, its
  current state returned). `running` is the only non-terminal transition after
  admission; the terminal writer stays the single terminal authority.
  """
  @spec mark_running(String.t(), keyword()) :: {:ok, map()} | {:error, :not_found | term()}
  def mark_running(id, opts \\ []) when is_binary(id) and is_list(opts) do
    with {:ok, context} <- Cutover.for_run(id, opts),
         {:ok, :recorded} <- machine(context, {:running, id}) do
      Repo.mark_harness_run_running(id, opts)
    end
  end

  @doc """
  Records throttled material progress (timestamps). Throttling is
  the caller's concern; the ledger stays dumb and writes what it is given.
  """
  @spec record_progress(String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, :not_found | term()}
  def record_progress(id, fields, opts \\ [])
      when is_binary(id) and is_map(fields) and map_size(fields) > 0 and is_list(opts) do
    Repo.update_harness_run(id, fields, opts)
  end

  @doc """
  Updates durable delivery state (`delivery_status`, `delivery_attempts`,
  `next_delivery_at`, `last_delivery_error`, `delivered_at`).
  """
  @spec mark_delivery(String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, :not_found | term()}
  def mark_delivery(id, fields, opts \\ [])
      when is_binary(id) and is_map(fields) and map_size(fields) > 0 and is_list(opts) do
    Repo.update_harness_run(id, fields, opts)
  end

  defp ensure_known_harness(name) do
    if Harnesses.member?(name), do: :ok, else: {:error, {:unknown_harness, name}}
  end

  defp ensure_admit_status(attrs) do
    case Map.get(attrs, :status) do
      status when status in @admit_statuses -> :ok
      other -> {:error, {:invalid_admit_status, other}}
    end
  end
end
