defmodule FermixCore.Coding.Executor do
  @moduledoc "Operations on one authorized execution computer, reached locally or through its home."
  require Logger

  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.Attachments
  alias FermixCore.Coding.Executor.Capacity
  alias FermixCore.Coding.Executor.Challenge
  alias FermixCore.Coding.Executor.Changes
  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.Execution
  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.History
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.NativeOutcomes
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Executor.Preview
  alias FermixCore.Coding.Executor.Reference
  alias FermixCore.Coding.Executor.Rename
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Executor.Spec
  alias FermixCore.Coding.Executor.Tail
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.MachineStore

  # Families of the contract's request types (`Protocol.types/0`), each
  # answered by one module; `Protocol.subset!/1` checks them as this module
  # compiles.
  @config_requests Protocol.subset!(~w(coding_configuration coding_acknowledge))
  @spec_requests Protocol.subset!(~w(coding_spec_files coding_spec_read coding_approve_spec))
  @controls Protocol.subset!(~w(coding_steer coding_rule_preview coding_answer))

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
    :agent,
    :model,
    :model_label,
    :mode,
    :effective,
    :failure,
    :vendor_message,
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
  # What a line keeps for the envelope and the home's own facts about a row.
  @envelope_bytes 16_384

  @spec call(map(), map()) :: {:ok, map()} | {:error, term()}
  def call(scope, %{"type" => "coding_continue"}) do
    with {:ok, agents} <- activate(scope, ~w(codex claude)) do
      {:ok, Map.put(facts(scope, agents), :continued, true)}
    end
  end

  def call(scope, %{"type" => "coding_login_" <> _} = req), do: Challenge.call(scope, req)

  def call(scope, %{"type" => "coding_check", "agent" => vendor}) do
    with {:ok, _} <- MachineStore.operation(:recheck_fences, server: scope.store),
         {:ok, [agent]} <- activate(scope, [vendor]),
         do: {:ok, agent}
  end

  def call(scope, %{"type" => "coding_refresh"}) do
    with {:ok, _} <- MachineStore.operation(:recheck_fences, server: scope.store),
         {:ok, agents} <- activate(scope, ~w(codex claude)),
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
      search: request["search"]
    }

    with {:ok, page} <- catalog(scope, {:list, scope, opts}) do
      {:ok, observation(scope, page)}
    end
  end

  def call(s, %{"type" => op} = req) when op in @config_requests, do: ConfigReview.call(s, req)

  def call(scope, %{"type" => "coding_options"} = req), do: Options.describe(scope, req)
  def call(scope, %{"type" => "coding_permission"} = req), do: Options.save(scope, req)

  def call(scope, %{"type" => "coding_destination", "folder_id" => id}),
    do: destination(scope, id)

  # A name reaches the CLI's own session before it is the owner's (`Rename`).
  def call(scope, %{"type" => "coding_update", "task_id" => id} = req) do
    with {:ok, task} <- task(scope, id) do
      if Map.has_key?(req, "title"),
        do: Rename.call(scope, task, req),
        else: catalog(scope, {:update, scope, req})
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
         {:ok, :approved} <- catalog(scope, {:grant, scope, id, rev}) do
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
    with {:ok, t} <- task(scope, id),
         do: catalog(scope, {:details, t, req["before_seq"], Map.get(req, "limit", 25)})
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
    with {:ok, task} <- task(scope, id),
         {:ok, activity} <- live(scope, id, 0) do
      # The open shows the kept Git state and asks for a new read, whose
      # change, if any, reaches the row; it never waits on Git.
      _asked = Changes.refresh(scope, task)
      :ok = shown(scope, task, &Shown.open/3)
      {tail, read} = tailed(scope, task)
      view = if tail, do: Map.put(opened(task), :tail, true), else: opened(task)
      activity = Map.reject(activity, fn {_, v} -> is_nil(v) end)
      view = view |> Map.merge(activity) |> Map.put(:executor_id, scope.executor_id)
      {:ok, if(req["history"], do: with_history(view, scope, task, req, read), else: view)}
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
    :ok = Shown.close(Keyword.get(scope.opts, :shown, Shown), scope, id)
    :ok = Tail.close(scope, id)
    with :ok <- Preview.close(scope, id), do: {:ok, %{closed: id, executor_id: scope.executor_id}}
  end

  def call(scope, %{"type" => "coding_forget", "task_id" => id, "expected_rev" => rev}) do
    with {:ok, :forgotten} <- catalog(scope, {:forget, scope, id, rev}),
         do: {:ok, %{forgotten: id}}
  end

  def call(scope, %{"type" => "coding_decision", "task_id" => task, "decision_id" => id}) do
    with {:ok, _} <- task(scope, task), do: Live.question(scope, task, id)
  end

  # `tail` says whether this app's tail runs, paused or not, so an app whose
  # tail ended opens the session again.
  def call(scope, %{"type" => "coding_live", "task_id" => id} = request) do
    with {:ok, task} <- task(scope, id) do
      :ok = shown(scope, task, &Shown.renew/3)
      tail = Tail.kept?(scope, id)

      with {:ok, view} <- live(scope, id, Map.get(request, "after_seq", 0)),
           do: {:ok, Map.put(view, :tail, tail)}
    end
  end

  def call(scope, %{"type" => "coding_status", "original_request_id" => id}),
    do: Execution.status(scope, id)

  def call(scope, %{"type" => "coding_turn"} = request), do: Execution.start(scope, request)

  def call(scope, %{"type" => "coding_cancel", "task_id" => id, "turn_id" => turn} = req) do
    ref = %{task_id: id, turn_id: turn}

    with {:ok, _} <- task(scope, id) do
      case MachineStore.operation({:turn, {:state, ref}}, server: scope.store) do
        {:ok, status} when status in ~w(stopping completed failed interrupted unknown) ->
          {:ok, %{status: Protocol.outcome(status)}}

        {:ok, _} ->
          Live.control(scope, req)

        {:error, :not_found} ->
          {:error, :wrong_turn}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def call(scope, %{"type" => type, "task_id" => id} = request) when type in @controls do
    with {:ok, _} <- task(scope, id), do: Live.control(scope, request)
  end

  def call(_scope, _request), do: {:error, :unsupported_operation}

  @spec task(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def task(scope, id) when is_map(scope) and is_binary(id) do
    with {:ok, task} <- catalog(scope, {:open, scope, id}),
         :ok <- Folders.recheck(task, scope, scope.opts),
         do: {:ok, task}
  end

  defp opened(task) do
    view = Map.take(task, @opened)
    failure = Protocol.failure(view.failure)
    Map.merge(view, %{failure: failure, failure_message: Protocol.failure_message(failure)})
  end

  defp observation(scope, %{coverage: []} = page),
    do: Map.put(page, :executor_id, scope.executor_id)

  defp observation(scope, page) do
    monitors = Index.status(Keyword.get(scope.opts, :index, Index))

    coverage =
      for row <- page.coverage do
        status = monitors[{scope.home, scope.owner, row.agent}]
        Map.put(row, :observation, observation_status(status))
      end

    Map.merge(page, %{executor_id: scope.executor_id, coverage: coverage})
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

  # The owner's own check always asks the CLI, whatever answer is kept.
  defp activate(scope, vendors) do
    opts = Keyword.get(scope.opts, :vendor_opts, [])

    results =
      for v <- vendors do
        {scope.home, scope.owner, v}
        |> AccountCheck.ask(opts, scope.opts)
        |> Challenge.surface(scope.opts)
      end

    if scope.authorized?.() do
      Enum.reduce_while(results, {:ok, []}, fn info, {:ok, all} ->
        activate_profile(scope, info, all)
      end)
    else
      {:error, :not_authorized}
    end
  end

  # Code follows whatever account the CLI is signed in to; which one stays
  # on this computer, for its sign-in alerts (`Store.LoginStatus`).
  defp activate_profile(scope, %{ready: true, account_id: _} = info, all) do
    case accept(scope, info) do
      :ok -> {:cont, {:ok, [Map.delete(info, :account_id) | all]}}
      {:error, why} -> {:halt, {:error, why}}
    end
  end

  defp activate_profile(scope, info, all) do
    key = {scope.home, scope.owner, info.vendor}

    case Index.not_ready(key, info.state, Keyword.get(scope.opts, :index, Index)) do
      :ok -> {:cont, {:ok, [info | all]}}
      {:error, reason} -> {:halt, {:error, reason}}
    end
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

  defp catalog(scope, op), do: MachineStore.operation({:catalog, op}, server: scope.store)

  # Only Claude Code lists who holds a session, so only its sessions are read.
  defp shown(scope, %{agent: "claude", task_id: id}, lease),
    do: lease.(Keyword.get(scope.opts, :shown, Shown), scope, id)

  defp shown(_scope, _task, _lease), do: :ok

  # A Fermix turn's own view while one runs, otherwise the app's tail.
  defp live(scope, id, after_seq) do
    if Live.active?(scope, id),
      do: Live.view(scope, id, after_seq),
      else: Tail.view(scope, id, after_seq)
  end

  # New items of a session reach the app on coding_live while it has the
  # session open. Without a tail, the app reads history again instead. What
  # the tail read to start is for the page read after it.
  defp tailed(scope, %{agent: agent} = task) when agent in ["claude", "codex"] do
    with {:ok, context} <- Reference.context(scope, task),
         {:ok, read} <- Tail.open(scope, task, history_opts(scope, context)) do
      {true, read}
    else
      {:error, reason} ->
        Logger.debug("Code does not follow this session's new items: #{inspect(reason)}")
        {false, nil}
    end
  end

  defp tailed(_scope, _task), do: {false, nil}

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
         do: {:ok, %{page | turns: turns}}
  end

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

  defp history_opts(scope, context) do
    scope.opts
    |> Keyword.get(:vendor_opts, [])
    |> Keyword.put(:reference, context)
    |> Keyword.put(:copies, Attachments.copies_dir(scope.opts))
  end
end
