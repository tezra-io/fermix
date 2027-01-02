defmodule FermixCore.Coding.Executor do
  @moduledoc "Operations on one authorized execution computer, reached locally or through its home."
  require Logger

  import FermixCore.Coding.Protocol, only: [is_run: 1]

  alias FermixCore.Coding.AppWords
  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Attachments
  alias FermixCore.Coding.Executor.Capacity
  alias FermixCore.Coding.Executor.Challenge
  alias FermixCore.Coding.Executor.Changes
  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.Decision
  alias FermixCore.Coding.Executor.Execution
  alias FermixCore.Coding.Executor.ExtraFolders
  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Goal
  alias FermixCore.Coding.Executor.History
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.Link
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.NativeOutcomes
  alias FermixCore.Coding.Executor.ObservedPolicy
  alias FermixCore.Coding.Executor.OneShot
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Executor.Permissions
  alias FermixCore.Coding.Executor.Preview
  alias FermixCore.Coding.Executor.Reference
  alias FermixCore.Coding.Executor.Rename
  alias FermixCore.Coding.Executor.Rewind
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Executor.Spec
  alias FermixCore.Coding.Executor.Tail
  alias FermixCore.Coding.Executor.TerminalCards
  alias FermixCore.Coding.Executor.Unapproved
  alias FermixCore.Coding.Executor.UsageCheck
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Coding.Usage
  alias FermixCore.Harness.MachineStore

  # Families of the contract's request types (`Protocol.types/0`), each
  # answered by one module; `Protocol.subset!/1` checks them as this module
  # compiles.
  @config_requests Protocol.subset!(~w(coding_configuration coding_acknowledge))
  @spec_requests Protocol.subset!(~w(coding_spec_files coding_spec_read coding_approve_spec))
  @controls Protocol.subset!(~w(coding_steer coding_stop_step coding_rule_preview coding_answer))
  # All that the home's own run may ask, which a chat or a job started.
  @of_a_run Protocol.subset!(~w(coding_turn coding_status coding_cancel coding_answer))

  # What a session's reply says of its row.
  @opened [
    :task_id,
    :revision,
    :title,
    :folder_id,
    :folder_revision,
    :folder_name,
    :project_id,
    :selected_model,
    :selected_model_label,
    :model_state,
    :effective_model,
    :effective_model_label,
    :active_turn_id,
    :active_agent,
    :observed_at,
    :updated_at,
    :last_result,
    :children,
    :configuration_pending,
    :restriction,
    :allowed_actions,
    :needs_input,
    :waiting_for,
    :started_by,
    :agent,
    :model,
    :model_label,
    :mode,
    :effective,
    :failure,
    :vendor_message,
    :limits_reached,
    :observed_model,
    :observed_model_label,
    :started_at,
    :last_activity,
    :ended_at,
    :notify_when_finished,
    :source_task,
    :source_revision,
    :spec_id,
    :purpose,
    :holder,
    :activity,
    :git
  ]
  # Past every limit an agent's check has of its own (`Host.check/2`).
  @agent_check_ms 90_000
  # What a live view says of a word that only some apps draw.
  @live %{stop_step: :stoppable, goal: :goal}
  # What a line keeps for the envelope and the home's own facts about a row.
  @envelope_bytes 16_384

  @typedoc """
  The work of the home's own run: its words, how long its turn may take, in milliseconds, and
  the model and the thinking level it names, if any. A start has the harness and the path of the
  folder beside them, and a run that goes on has the session's task.
  """
  @type work :: %{
          required(:text) => String.t(),
          required(:limit_ms) => pos_integer(),
          optional(:agent) => String.t(),
          optional(:folder) => Path.t(),
          optional(:task_id) => String.t(),
          optional(:model) => String.t() | nil,
          optional(:effort) => String.t() | nil,
          optional(atom()) => term()
        }

  @typedoc "A request that waits for an answer in a run's turn, as the run reads it."
  @type request :: Decision.request()

  @typedoc """
  The owner's answer to a request of their run's turn, by its ID and its digest as the run read
  them (`t:request/0`).
  """
  @type answer :: %{decision_id: String.t(), digest: String.t(), answer: :allow_once | :deny}

  @typedoc """
  What the home's own run asks: `:status` is what became of its start, or of its go-on, and
  `:requests` what waits for an answer in its turn.
  """
  @type asked ::
          {:start, work()} | {:go_on, work()} | :stop | :status | :requests | {:answer, answer()}

  @doc """
  What the home's own run asks of this computer (`Coding.Home.Runs`), for a run's scope only.
  Its requests are made here (`OneShot`), and come in where every other does (`call/2`).
  """
  @spec run(map(), asked()) :: {:ok, map() | [request()]} | {:error, term()}
  def run(scope, asked) when is_run(scope), do: OneShot.ask(scope, asked)

  @spec call(map(), map()) :: {:ok, map()} | {:error, term()}
  def call(scope, %{"type" => type}) when is_run(scope) and type not in @of_a_run,
    do: {:error, :not_for_a_run}

  def call(scope, %{"type" => "coding_continue"}) do
    with {:ok, agents} <- activate(scope, offered(scope), &UsageCheck.beside/4) do
      {:ok, Map.put(facts(scope, agents), :continued, true)}
    end
  end

  def call(scope, %{"type" => "coding_login_" <> _} = req), do: Challenge.call(scope, req)

  def call(scope, %{"type" => "coding_check", "agent" => vendor}) do
    with {:ok, _} <- MachineStore.operation(:recheck_fences, server: scope.store),
         {:ok, [agent]} <- activate(scope, [vendor], &UsageCheck.again/4),
         do: {:ok, agent}
  end

  def call(scope, %{"type" => "coding_refresh"}) do
    with {:ok, _} <- MachineStore.operation(:recheck_fences, server: scope.store),
         {:ok, agents} <- activate(scope, offered(scope), &UsageCheck.beside/4),
         do: {:ok, facts(scope, agents)}
  end

  def call(scope, %{"type" => "coding_changes", "cursor" => cursor} = request) do
    with {:ok, page} <- catalog(scope, {:changes, scope, cursor, Map.get(request, "limit", 50)}),
         do: {:ok, observation(scope, page)}
  end

  def call(scope, %{"type" => "coding_list"} = request) do
    opts = %{
      limit: Map.get(request, "limit", 50),
      project_id: request["project_id"],
      cursor: request["cursor"],
      archived: request["archived"],
      filter: request["filter"],
      search: request["search"],
      automated: request["automated"]
    }

    with {:ok, page} <- catalog(scope, {:list, scope, opts}) do
      {:ok, observation(scope, page)}
    end
  end

  def call(s, %{"type" => op} = req) when op in @config_requests, do: ConfigReview.call(s, req)

  def call(scope, %{"type" => "coding_options"} = req), do: Options.describe(scope, req)
  def call(scope, %{"type" => "coding_commands"} = req), do: Options.commands(scope, req)
  def call(scope, %{"type" => "coding_permission"} = req), do: Options.save(scope, req)

  def call(scope, %{"type" => "coding_destination", "folder_id" => id}),
    do: destination(scope, id)

  # A name reaches the CLI's own session before it is the owner's (`Rename`).
  def call(scope, %{"type" => "coding_update", "task_id" => id} = req) do
    with {:ok, task} <- task(scope, id) do
      if Map.has_key?(req, "title"),
        do: Rename.call(scope, task, req),
        else: update(scope, req)
    end
  end

  def call(scope, %{"type" => "coding_folders"} = request), do: Folders.page(scope, request)

  def call(scope, %{"type" => "coding_ungrant", "folder_id" => id, "expected_rev" => rev}) do
    with {:ok, {:revoked, lost}} <- catalog(scope, {:ungrant, scope, id, rev}) do
      registry = Keyword.get(scope.opts, :registry, FermixCore.Coding.Registry)
      Enum.each(lost, &Live.revoke(registry, {scope.home, &1}))
      {:ok, %{folder_id: id, approved: false}}
    end
  end

  def call(scope, %{"type" => "coding_grant", "folder_id" => id, "expected_rev" => rev}) do
    with {:ok, current} <- catalog(scope, {:folder, scope, id}),
         {:ok, %{folder_id: ^id}} <- Folders.folder(current.cwd, scope, scope.opts),
         {:ok, :approved} <- catalog(scope, {:grant, scope, id, rev}),
         :ok <- Activity.look(scope.opts) do
      destination(scope, id)
    else
      {:ok, _} -> {:error, :folder_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  def call(scope, %{"type" => "coding_children", "task_id" => id} = req) do
    with {:ok, _} <- task(scope, id),
         do: catalog(scope, {:children, scope, id, req["cursor"], Map.get(req, "limit", 25)})
  end

  def call(scope, %{"type" => "coding_details", "task_id" => id} = req) do
    with {:ok, %{} = t} <- look(scope, id),
         {:ok, details} <-
           catalog(scope, {:details, t, req["before_seq"], Map.get(req, "limit", 25)}),
         {:ok, details} <- ExtraFolders.put(details, scope, t) do
      {:ok, Goal.put(details, scope, t)}
    else
      {:ok, {:unapproved, session}} -> Unapproved.details(scope, session, req)
      {:error, reason} -> {:error, reason}
    end
  end

  def call(scope, %{"type" => "coding_history", "task_id" => id} = request) do
    with {:ok, task} <- task(scope, id), {:ok, context} <- Reference.context(scope, task) do
      :ok = shown(scope, task, &Shown.renew/3)
      opts = history_opts(scope, context)
      page(scope, task, request, Keyword.put(opts, :read, followed(scope, task, request, opts)))
    end
  end

  def call(scope, %{"type" => "coding_notify", "task_id" => id} = req) do
    with {:ok, t} <- task(scope, id), do: NativeOutcomes.notify(scope, t, req)
  end

  # The live view or the tail begins before the history page is read, so what
  # is written meanwhile is on the page, in what follows it, or in both.
  def call(scope, %{"type" => "coding_open", "task_id" => id} = req) do
    with {:ok, %{} = task} <- look(scope, id),
         {:ok, folders} <- ExtraFolders.put(%{}, scope, task),
         {:ok, activity} <- live(scope, task, 0) do
      # The open shows the kept Git state and asks for a new read, whose
      # change, if any, reaches the row; it never waits on Git.
      _asked = Changes.refresh(scope, task)
      :ok = shown(scope, task, &Shown.open/3)
      {tail, read} = tailed(scope, task)
      view = task |> opened() |> askable(scope) |> Map.merge(folders)
      view = if tail, do: Map.put(view, :tail, true), else: view
      activity = activity |> Map.delete(:goal) |> Map.reject(fn {_, v} -> is_nil(v) end)
      view = view |> Map.merge(activity) |> Map.put(:executor_id, scope.executor_id)
      view = view |> with_observed(scope, task, :warning) |> Goal.put(scope, task)
      {:ok, if(req["history"], do: with_history(view, scope, task, req, read), else: view)}
    else
      {:ok, {:unapproved, session}} -> Unapproved.open(scope, session, req)
      {:error, reason} -> {:error, reason}
    end
  end

  def call(scope, %{"type" => op} = req) when op in @spec_requests, do: Spec.call(scope, req)

  def call(scope, %{"type" => "coding_files", "task_id" => id} = req) do
    with {:ok, t} <- task(scope, id), do: Files.page(scope, t, req)
  end

  def call(scope, %{"type" => "coding_changed_files", "task_id" => id} = req) do
    with {:ok, t} <- task(scope, id), do: Changes.page(scope, t, req)
  end

  def call(scope, %{"type" => "coding_preview", "task_id" => id} = req) do
    with {:ok, t} <- task(scope, id), do: Preview.open(scope, t, req)
  end

  def call(scope, %{"type" => "coding_blob", "task_id" => id} = req) do
    with {:ok, t} <- task(scope, id), do: Preview.fetch(scope, t, req)
  end

  def call(scope, %{"type" => "coding_release", "task_id" => id, "blob_id" => blob}) do
    with :ok <- Preview.close(scope, {id, blob}), do: {:ok, %{closed: blob}}
  end

  def call(scope, %{"type" => "coding_close", "task_id" => id}) do
    :ok = closed(scope, id)
    :ok = Tail.close(scope, id)
    with :ok <- Preview.close(scope, id), do: {:ok, %{closed: id, executor_id: scope.executor_id}}
  end

  def call(scope, %{"type" => "coding_forget", "task_id" => id, "expected_rev" => rev}) do
    with {:ok, :forgotten} <- catalog(scope, {:forget, scope, id, rev}),
         :ok <- Activity.look(scope.opts),
         do: {:ok, %{forgotten: id}}
  end

  def call(scope, %{"type" => "coding_decision", "task_id" => task, "decision_id" => id}) do
    with {:ok, _} <- task(scope, task),
         {:ok, card} <- TerminalCards.question(scope, task, id),
         do: {:ok, answerable(card, scope)}
  end

  def call(scope, %{"type" => "coding_rewind", "task_id" => id, "item_id" => item}) do
    with {:ok, task} <- task(scope, id), do: Rewind.look(scope, task, item)
  end

  def call(scope, %{"type" => "coding_goal", "task_id" => id} = req) do
    with {:ok, task} <- task(scope, id), do: Goal.change(scope, task, req)
  end

  # `tail` says whether this app's tail runs, paused or not, so an app whose
  # tail ended opens the session again. An open warns of a file it cannot read,
  # and so does a tail as it ends.
  def call(scope, %{"type" => "coding_live", "task_id" => id} = request) do
    with {:ok, %{} = task} <- look(scope, id) do
      :ok = shown(scope, task, &Shown.renew/3)
      tail = Tail.kept?(scope, task)

      with {:ok, view} <- live(scope, task, Map.get(request, "after_seq", 0)),
           do: {:ok, view |> Map.put(:tail, tail) |> with_observed(scope, task, :debug)}
    else
      {:ok, {:unapproved, session}} -> Unapproved.live(scope, session, request)
      {:error, reason} -> {:error, reason}
    end
  end

  def call(scope, %{"type" => "coding_status", "original_request_id" => id}),
    do: Execution.status(scope, id)

  def call(scope, %{"type" => "coding_turn"} = request), do: Execution.start(scope, request)

  def call(scope, %{"type" => "coding_cancel", "task_id" => id, "turn_id" => turn} = req) do
    ref = %{task_id: id, turn_id: turn}

    with :ok <- to_stop(scope, turn),
         :ok <- stoppable(scope, id) do
      case MachineStore.operation({:turn, {:state, ref}}, server: scope.store) do
        {:ok, status} when status in ~w(stopping completed failed interrupted unknown) ->
          {:ok, %{status: Protocol.outcome(status)}}

        {:ok, _} ->
          control(scope, req)

        {:error, :not_found} ->
          {:error, :wrong_turn}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def call(scope, %{"type" => type, "task_id" => _} = request) when type in @controls,
    do: controlled(scope, request)

  def call(_scope, _request), do: {:error, :unsupported_operation}

  # The owner stops any turn of theirs, and a run the one that is its own work.
  defp to_stop(scope, turn) when is_run(scope), do: OneShot.own_turn(scope, turn)
  defp to_stop(_scope, _turn), do: :ok

  # A stop needs nothing of the session but that it may be looked at, in either form.
  defp stoppable(scope, id) do
    case look(scope, id) do
      {:ok, {:unapproved, _session}} -> :ok
      {:ok, %{}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # The owner's answer, which their run passes on to its own turn. As a stop, it needs no folder
  # that the owner approved.
  defp controlled(scope, request) when is_run(scope) do
    with :ok <- OneShot.own_answer(scope, request), do: control(scope, request)
  end

  defp controlled(scope, %{"task_id" => id} = request) do
    with {:ok, task} <- task(scope, id), do: control(scope, task, request)
  end

  # The answer to a request that waits in the owner's terminal goes there. None waits
  # beside a turn that Fermix runs: the store takes no such request while one runs
  # (`Store.TerminalRequests`), and starts no turn while one waits. So a turn that runs
  # has the answer first, and only where none takes it is the store asked whose it is.
  defp control(scope, task, %{"decision_id" => decision} = request) do
    with {:error, :inactive} <- Live.control(scope, request),
         {:ok, true} <- TerminalCards.terminals?(scope, task.task_id, decision) do
      TerminalCards.control(scope, task, request)
    else
      {:ok, false} -> untaken(scope, request)
      answered -> answered
    end
  end

  defp control(scope, _task, request), do: control(scope, request)

  defp control(scope, request) do
    with {:error, :inactive} <- Live.control(scope, request), do: untaken(scope, request)
  end

  # A turn that is over has nobody left to take a control, and nothing took it:
  # the owner is told so, and may send it again at once.
  defp untaken(scope, %{"task_id" => id, "turn_id" => turn}) do
    ref = %{task_id: id, turn_id: turn}

    case MachineStore.operation({:turn, {:state, ref}}, server: scope.store) do
      {:ok, status} when status in ~w(completed failed interrupted unknown) ->
        {:error, :already_terminal}

      {:ok, status} when is_binary(status) ->
        {:error, :inactive}

      {:error, :not_found} ->
        {:error, :wrong_turn}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec task(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def task(scope, id) when is_map(scope) and is_binary(id) do
    with {:ok, task} <- catalog(scope, {:open, scope, id}), do: there(scope, task)
  end

  # As `task/2`, and for who is shown it (`shown_runs?/1`) a run's session in a folder the
  # owner has not approved as `{:unapproved, session}`, whose folder is not read: it is
  # `Unapproved`'s to tell, and its turn can be stopped. Whoever asks this way matches both
  # forms by name.
  defp look(scope, id) do
    way = if shown_runs?(scope), do: :look, else: :open

    case catalog(scope, {way, scope, id}) do
      {:ok, {:unapproved, session}} -> {:ok, {:unapproved, session}}
      {:ok, %{} = task} -> there(scope, task)
      {:error, reason} -> {:error, reason}
    end
  end

  # Whether `scope` is shown how a run's session stands while its folder waits for the owner's
  # approval: an app that said it can show that, and a run, which is no app. Both what the list
  # offers of such a session and what answers for it go by this.
  defp shown_runs?(scope), do: is_run(scope) or AppWords.takes?(scope, :runs)

  defp there(scope, task),
    do: with(:ok <- Folders.recheck(task, scope, scope.opts), do: {:ok, task})

  defp opened(task) do
    view = Map.take(task, @opened)
    failure = Protocol.failure(view.failure)

    Map.merge(view, %{
      failure: failure,
      failure_message: Protocol.failure_message(failure, task.agent)
    })
  end

  # An app that says nothing of shortening a session, of going back in one or of its goal is
  # told of no such action. One that is not shown how a run's session stands before its folder is
  # approved is offered neither to open it nor to stop its turn.
  defp askable(row, scope) do
    untold =
      for {word, action} <- [compact: "compact", rewind: "restore_files", goal: "goal"],
          not AppWords.draws?(scope, word),
          do: action

    Map.update!(row, :allowed_actions, &((&1 -- untold) -- unshown(row, scope)))
  end

  defp unshown(%{restriction: "access_required"}, scope),
    do: if(shown_runs?(scope), do: [], else: Pages.looks())

  defp unshown(_row, _scope), do: []

  # What the other app runs the session with, where that app ran its newest turn.
  defp with_observed(view, scope, %{outside: true} = task, level) do
    source = Watcher.source(%{vendor: task.agent}, Keyword.get(scope.opts, :vendor_opts, []))
    values = ObservedPolicy.known(source, task, level)
    Map.put(view, :observed_policy, Permissions.observed(task.agent, values))
  end

  defp with_observed(view, _scope, _task, _level), do: view

  defp observation(scope, page) do
    page = %{page | rows: Enum.map(page.rows, &askable(&1, scope))}
    observed(scope, Map.put(page, :executor_id, scope.executor_id))
  end

  defp observed(_scope, %{coverage: []} = page), do: page

  defp observed(scope, page) do
    monitors = Index.status(Keyword.get(scope.opts, :index, Index))

    coverage =
      for row <- page.coverage do
        status = monitors[{scope.home, scope.owner, row.agent}]
        Map.put(row, :observation, observation_status(status))
      end

    %{page | coverage: coverage}
  end

  defp observation_status(%{watching: :native}), do: "live"
  defp observation_status(%{watching: kind}) when kind in [:starting, :checking], do: "starting"
  defp observation_status(%{}), do: "refresh_only"
  defp observation_status(nil), do: "paused"

  defp destination(scope, id) do
    with {:ok, %{approved: true} = r} <- catalog(scope, {:folder, scope, id}),
         {:ok, %{folder_id: ^id} = physical} <- Folders.folder(r.cwd, scope, scope.opts) do
      destination = %{
        approved: true,
        folder_id: id,
        folder_revision: r.revision,
        project_id: physical.project_id,
        name: Path.basename(physical.cwd)
      }

      if physical.cwd == physical.root,
        do: {:ok, destination},
        else: {:ok, Map.put(destination, :worktree_name, Path.basename(physical.root))}
    else
      {:ok, _} -> {:error, :access_required}
      {:error, reason} -> {:error, reason}
    end
  end

  defp facts(scope, agents) do
    bytes = Keyword.get_lazy(scope.opts, :total_memory_bytes, &Capacity.total/0)
    Map.merge(Capacity.facts(bytes), %{agents: agents, executor_id: scope.executor_id})
  end

  # Every harness of this computer that the home knows, in the order of their names: the
  # order a refresh has always told them in, and not the one of the computer's offer.
  defp offered(scope), do: scope |> Link.known(Harnesses.names(scope.opts)) |> Enum.sort()

  # Each agent is asked in a process of its own, which takes in what that agent
  # answers, so neither waits for the other or loses to its fault. The reply
  # says every agent asked; it is an error only once no answer was taken in. What is left
  # of its plan is read by `read`, which runs its check. For an app that draws none, the
  # check is all that runs.
  defp activate(scope, vendors, read) do
    supervisor = Keyword.get(scope.opts, :task_supervisor, FermixCore.TaskSupervisor)

    opts = [
      timeout: Keyword.get(scope.opts, :agent_check_ms, @agent_check_ms),
      on_timeout: :kill_task,
      max_concurrency: length(vendors)
    ]

    taken =
      supervisor
      |> Task.Supervisor.async_stream_nolink(vendors, &taken_in(scope, &1, read), opts)
      |> Enum.zip_with(vendors, &answer/2)

    faults = for {:error, reason, _unread} <- taken, do: reason

    cond do
      not scope.authorized?.() -> {:error, :not_authorized}
      faults != [] and length(faults) == length(taken) -> {:error, hd(faults)}
      true -> {:ok, Enum.map(taken, &elem(&1, tuple_size(&1) - 1))}
    end
  end

  # The owner's own check always asks the CLI, whatever answer is kept. So what a CLI said
  # as it refused (`vendor_message`) is of this check: it is answered, and recorded nowhere.
  defp taken_in(scope, vendor, read) do
    key = {scope.home, scope.owner, vendor}
    vendor_opts = Keyword.get(scope.opts, :vendor_opts, [])
    check = fn -> AccountCheck.ask(key, vendor_opts, scope.opts) end
    draws? = Usage.told_to?(scope)
    {found, usage} = if draws?, do: read.(key, vendor_opts, scope, check), else: {check.(), nil}
    info = Challenge.surface(found, scope.opts)

    if scope.authorized?.(),
      do: {record(scope, info), info |> Map.delete(:account_id) |> used(usage)},
      else: {{:error, :not_authorized}, info}
  end

  defp used(info, nil), do: info
  defp used(info, usage), do: Map.put(info, :usage, Usage.told(usage))

  defp answer({:ok, {:ok, info}}, _vendor), do: {:ok, info}

  defp answer({:ok, {{:error, reason}, _info}}, vendor),
    do: {:error, reason, unread(vendor, reason)}

  defp answer({:exit, reason}, vendor), do: {:ok, unread(vendor, reason)}

  # A check that ended without an answer, or one whose answer Code could not
  # take in, says nothing of the sign-in.
  defp unread(vendor, reason) do
    Logger.warning("Code could not take in its check of #{vendor}: #{inspect(reason)}")
    %{vendor: vendor, state: :worker_unavailable, ready: false, recovery: nil}
  end

  # Code follows whatever account the CLI is signed in to; which one stays
  # on this computer, for its sign-in alerts (`Store.LoginStatus`).
  defp record(scope, %{ready: true, account_id: _} = info), do: accept(scope, info)

  defp record(scope, info) do
    key = {scope.home, scope.owner, info.vendor}
    Index.not_ready(key, info.state, Keyword.get(scope.opts, :index, Index))
  end

  defp accept(scope, info) do
    source = %{
      home: scope.home,
      owner: scope.owner,
      executor_id: scope.executor_id,
      vendor: info.vendor,
      account_id: info.account_id,
      expires_at: info[:expires_at],
      checked_at: info[:checked_at],
      generation: Protocol.digest(%{home: scope.home})
    }

    Index.activate(source, Keyword.get(scope.opts, :index, Index))
  end

  # What waits for a session goes back as its owner archives it.
  defp update(scope, req) do
    with {:ok, updated} <- catalog(scope, {:update, scope, req}) do
      if req["archived"], do: Activity.look(scope.opts)
      {:ok, updated}
    end
  end

  defp catalog(scope, op), do: MachineStore.operation({:catalog, op}, server: scope.store)

  # Who has a session open is asked again while an app has it open here, of a harness
  # that can be asked.
  defp shown(scope, %{agent: agent, task_id: id}, lease) do
    if Harnesses.can?(agent, :holds), do: lease.(asker(scope, agent), scope, id), else: :ok
  end

  # A close names no harness, and the session can be forgotten by now, so whichever
  # process has it takes note.
  defp closed(scope, id) do
    for name <- Harnesses.names(scope.opts),
        Harnesses.can?(name, :holds),
        do: :ok = Shown.close(asker(scope, name), scope, id)

    :ok
  end

  defp asker(scope, agent), do: Keyword.get(scope.opts, :shown) || Shown.server(agent)

  # A Fermix turn's own view while one runs, otherwise the app's tail, with what
  # the owner's terminal waits for.
  defp live(scope, %{task_id: id} = task, after_seq) do
    shown =
      if Live.active?(scope, id),
        do: Live.view(scope, id, after_seq),
        else: tailed(scope, task, after_seq)

    with {:ok, %{pending: cards} = view} <- shown do
      view = %{view | pending: Enum.map(cards, &answerable(&1, scope))}
      untold = for word <- [:stop_step, :goal], not AppWords.draws?(scope, word), do: @live[word]
      {:ok, Map.drop(view, untold)}
    end
  end

  # An app that cannot send the owner's reason with a no is told of no choice that takes it.
  defp answerable(card, scope),
    do: if(AppWords.draws?(scope, :reason), do: card, else: Decision.unreasoned(card))

  defp tailed(scope, %{task_id: id} = task, after_seq) do
    with {:ok, view} <- Tail.view(scope, id, after_seq),
         do: {:ok, TerminalCards.laid(view, scope, task)}
  end

  # New items of a session reach the app on coding_live while it has the
  # session open. Without a tail, the app reads history again instead. What
  # the tail read to start is for the page read after it.
  defp tailed(scope, task) do
    with {:ok, context} <- Reference.context(scope, task),
         {:ok, read} <- Tail.open(scope, task, history_opts(scope, context)) do
      {true, read}
    else
      {:error, reason} ->
        Logger.debug("Code does not follow this session's new items: #{inspect(reason)}")
        {false, nil}
    end
  end

  # The newest page of a session follows its tail; any other keeps the tail.
  defp followed(scope, task, request, opts) do
    with nil <- request["cursor"] || request["subagent"],
         {:ok, read} <- Tail.resume(scope, task, opts) do
      read
    else
      {:error, reason} ->
        Logger.debug("Code's tail of this session has yet to start again: #{inspect(reason)}")
        nil

      _older_or_none ->
        :ok = Tail.renew(scope, task.task_id)
        nil
    end
  end

  defp page(scope, task, request, opts) do
    with {:ok, page} <- History.page(task, scope.client, request, opts),
         {:ok, turns} <- catalog(scope, {:turns, task, page.turns}),
         {:ok, items} <- TerminalCards.denied(scope, task, page.items) do
      items = Enum.reduce(turns, items, &with_unread/2)
      {:ok, %{page | items: items, turns: Enum.map(turns, &Map.delete(&1, :unread))}}
    end
  end

  # No transcript holds the steers a turn ended without reading, so they stand
  # after what the page has of that turn. One turn on two pages has them on
  # both, as the same items.
  defp with_unread(%{unread: unread, turn_ref: ref}, items) do
    {later, until} = items |> Enum.reverse() |> Enum.split_while(&(&1[:turn_ref] != ref))
    steers = Enum.map(unread, &Map.put(&1, :turn_ref, ref))
    Enum.reverse(until) ++ steers ++ Enum.reverse(later)
  end

  defp with_unread(_turn, items), do: items

  # A page that cannot be read never refuses the open.
  defp with_history(view, scope, task, req, read) do
    if "history" in task.allowed_actions do
      with {:ok, context} <- Reference.context(scope, task),
           opts = Keyword.put(history_opts(scope, context), :read, read),
           {:ok, page} <- page(scope, task, Map.take(req, ["limit"]), opts),
           {:ok, view} <- fitting(Map.put(view, :history, page)) do
        view
      else
        {:error, reason} ->
          Map.merge(view, %{history: nil, history_error: Protocol.error(nil, reason).code})
      end
    else
      Map.put(view, :history, nil)
    end
  end

  # A long turn's live view and a long item on the page can pass one line
  # together. The app then asks for the page alone.
  defp fitting(view) do
    if byte_size(Jason.encode!(view)) <= Protocol.line_bytes() - @envelope_bytes,
      do: {:ok, view},
      else: {:error, :frame_too_large}
  end

  # A harness that reads a session by starting its program in the session's folder asks first
  # whether one may start there, as a turn does (`ReplayHistory`).
  defp history_opts(scope, context) do
    scope.opts
    |> Keyword.get(:vendor_opts, [])
    |> Keyword.put(:reference, context)
    |> Keyword.put(:copies, Attachments.copies_dir(scope.opts))
    |> Keyword.put(:before_launch, &ConfigReview.before_launch(scope, &1))
  end
end
