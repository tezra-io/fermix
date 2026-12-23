defmodule FermixCore.Coding.Executor.Options do
  @moduledoc """
  Owner-visible native choices. Each choice belongs to one host, approved
  folder and configuration revision, under whatever account the CLI is
  signed in to. A preference is a local setting. A draft override never
  writes provider or Fermix configuration.
  """
  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.Permissions
  alias FermixCore.Coding.Executor.Provider
  alias FermixCore.Coding.Executor.ReviewPolicy
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.ModelLabels
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig

  # An effort reads as the word Fermix's own model settings use for it
  # (`Management.Settings.Providers`); one Fermix has no word for reads as
  # the vendor's, its first letter a capital. The CLI is sent the vendor's.
  @effort_words %{
    "none" => "None",
    "minimal" => "Minimal",
    "low" => "Low",
    "medium" => "Medium",
    "high" => "High",
    "xhigh" => "Extra high",
    "max" => "Maximum"
  }

  # A linked computer stops a request at its deadline (`Computers.Invocation`,
  # 30 s unless the home names one). One that may ask the CLI covers a whole
  # Send with each wait at its limit: the CLI's version (5 s), the account
  # check (45 s) and the settings probe with its model list on one page
  # (85 s), all twice when a kept session must unload in between (30 s),
  # then the store.
  @deadline_ms 330_000

  @doc "The deadline a home gives a request that may ask the CLI on a linked computer."
  @spec deadline_ms() :: pos_integer()
  def deadline_ms, do: @deadline_ms

  @spec describe(map(), map()) :: {:ok, map()} | {:error, term()}
  def describe(s, req) when is_map(s) and is_map(req) do
    with {:ok, task} <- target(s, req),
         {:ok, info} <- look(s, task) do
      page(info.view, req["cursor"])
    end
  end

  @doc "Continue after an offered, policy-bound model handle. A different inventory invalidates the page."
  @spec page(map(), String.t() | nil) :: {:ok, map()} | {:error, atom()}
  def page(%{models: models} = view, cursor) when is_list(models) do
    with {:ok, rest} <- start(models, cursor) do
      size = byte_size(Jason.encode!(%{view | models: []}))
      {rows, _} = Enum.reduce_while(Enum.take(rest, 50), {[], size}, &budget/2)
      finish_page(view, rest, rows)
    end
  end

  defp start(models, nil), do: {:ok, models}

  defp start(models, cursor) do
    case Enum.drop_while(models, &(&1.id != cursor)) do
      [_ | remaining] -> {:ok, remaining}
      [] -> {:error, :stale_page}
    end
  end

  defp budget(model, {prior, bytes} = state) do
    total = bytes + byte_size(Jason.encode!(model)) + 1
    if total > 28_000, do: {:halt, state}, else: {:cont, {[model | prior], total}}
  end

  defp finish_page(_, [_ | _], []), do: {:error, :model_limit}

  defp finish_page(view, rest, rows) do
    next = if length(rest) > length(rows), do: hd(rows).id
    {:ok, Map.merge(view, %{models: Enum.reverse(rows), next_cursor: next})}
  end

  @spec reviewer(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def reviewer(s, task, req) when is_map(s) and is_map(task) and is_map(req) do
    opts = vendor_opts(s)

    with {:ok, policy} <- ReviewPolicy.settings(req["agent"], opts),
         {:ok, folder} <- catalog(s, {:folder, s, task.folder_id}) do
      target =
        Map.merge(task, %{
          agent: req["agent"],
          folder_revision: folder.revision,
          native_id: nil,
          model_provider: nil,
          model: nil,
          effective: nil,
          review_policy: policy
        })

      with {:ok, info} <- ReviewPolicy.isolated(policy, opts, &inspect_reviewer(s, target, &1)),
           do: {:ok, Map.put(info, :session_models, session_models(info, task, req["agent"]))}
    end
  end

  # The rows that run the model the session itself runs, by their handles: it
  # would review its own work. A session names a model whole, while a row can
  # name it by an alias.
  defp session_models(%{host: host, view: view}, %{agent: agent, model: model}, agent)
       when is_binary(model) do
    for row <- host.models, runs?(row, [model]), do: elem(model(view.policy_revision, row), 0)
  end

  defp session_models(_info, _task, _reviewer), do: []

  defp inspect_reviewer(s, target, safe) do
    scoped = %{s | opts: Keyword.put(s.opts, :vendor_opts, safe)}

    with {:ok, info} <- look(scoped, target),
         do: {:ok, Map.merge(info, %{policy: target.review_policy, target: target})}
  end

  @spec review_program(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def review_program(s, info, req) when is_map(s) and is_map(info) and is_map(req) do
    with :ok <- fresh(info.view, req),
         {:ok, model, effort} <- selection(info, req),
         :ok <- eligible(info.host, info.policy.permissions, model) do
      fields = %{
        permissions: info.policy.permissions,
        model: model,
        effort: effort,
        mode_id: "review"
      }

      with {:ok, plan} <- Provider.plan(info.target, info.host, fields, vendor_opts(s)) do
        flags = ReviewPolicy.launch_flags(info.policy, info.host[:ultracode])
        {:ok, Map.merge(plan, %{argv: plan.argv ++ flags, review: true, steer: false, note: nil})}
      end
    end
  end

  @spec save(map(), map()) :: {:ok, map()} | {:error, term()}
  def save(s, req) when is_map(s) and is_map(req) do
    with {:ok, t} <- target(s, req),
         {:ok, info} <- look(s, t),
         :ok <- fresh(info.view, req),
         {:ok, p} <- permission(info.view, req["permission_id"]) do
      catalog(s, {:save_preference, s, t.agent, req["expected_rev"], p})
    end
  end

  @doc """
  The launch plan of a Send, the host facts it was built from and the
  account the CLI was signed in to when they were read.
  """
  @spec prepare(map(), map(), map()) ::
          {:ok, map(), map(), String.t() | nil} | {:error, term()}
  def prepare(t, req, s) when is_map(t) and is_map(req) and is_map(s) do
    with {:ok, info} <- look(s, t),
         :ok <- fresh(info.view, req),
         {:ok, p} <- permission(info.view, req["permission_id"]),
         {:ok, model, effort} <- selection(info, req),
         :ok <- eligible(info.host, p, model),
         {:ok, ultracode} <- switch(info, req) do
      selected = %{
        permissions: p,
        model: model,
        effort: effort,
        ultracode: ultracode,
        mode_id: p["mode"] || p["sandbox"]
      }

      with {:ok, plan} <- Provider.plan(t, info.host, selected, vendor_opts(s)),
           do: {:ok, plan, info.host, info.login}
    end
  end

  @doc "The options a vendor CLI of scope `s` runs with: its vendor settings and the scope's worker."
  @spec vendor_opts(map()) :: keyword()
  def vendor_opts(%{opts: opts} = s) when is_list(opts) do
    vendor = Keyword.get(s.opts, :vendor_opts, [])
    Keyword.merge(vendor, Keyword.take(s.opts, [:worker]))
  end

  defp fresh(view, req) do
    if view.policy_revision == req["policy_revision"], do: :ok, else: {:error, :stale_options}
  end

  defp eligible(host, choice, model) do
    if Permissions.eligible?(host, choice, model),
      do: :ok,
      else: {:error, :permission_unavailable}
  end

  defp permission(%{selected_permission_id: id, selected: p}, nil) when is_binary(id),
    do: {:ok, p}

  defp permission(view, id) when is_binary(id) do
    case Enum.find(view.permissions, &(&1.id == id)) do
      %{values: values} -> {:ok, values}
      nil -> {:error, :invalid_permission}
    end
  end

  defp permission(_, _), do: {:error, :permission_required}

  defp selection(info, %{"model_id" => id} = req) do
    with %{model: name, efforts: efforts} <- Map.get(info.models, id),
         {:ok, value} <- effort(efforts, req["effort_id"]) do
      {:ok, name, value}
    else
      nil -> {:error, :invalid_model}
      {:error, reason} -> {:error, reason}
    end
  end

  defp selection(_, %{"effort_id" => _}), do: {:error, :invalid_effort}
  defp selection(info, _), do: {:ok, info.preserve, info.effort}

  defp effort(_, nil), do: {:ok, nil}

  defp effort(options, id) do
    case List.keyfind(options, id, 0) do
      {^id, value} -> {:ok, value}
      nil -> {:error, :invalid_effort}
    end
  end

  # The Ultracode position a Send runs with: the one it names, else the one
  # the options show, nil where the CLI offers no switch.
  defp switch(%{ultracode: nil}, %{"ultracode" => _}), do: {:error, :ultracode_unavailable}
  defp switch(_info, %{"ultracode" => on}) when is_boolean(on), do: {:ok, on}
  defp switch(info, _req), do: {:ok, info.ultracode}

  # A session shows what its latest Fermix turn ran with, so every device
  # shows one position, and a fork its source's; with none kept, what the
  # CLI reports in effect.
  defp position(nil, _kept), do: nil
  defp position(reported, nil) when is_boolean(reported), do: reported
  defp position(_reported, kept) when is_boolean(kept), do: kept

  defp target(s, %{"task_id" => id} = req) do
    with {:ok, task} <- catalog(s, {:open, s, id}),
         true <- task.agent == req["agent"] and task.folder_id == req["folder_id"],
         :ok <- between_turns(task),
         :ok <- Folders.recheck(task, s, s.opts),
         {:ok, folder} <- catalog(s, {:folder, s, task.folder_id}) do
      {:ok, Map.put(task, :folder_revision, folder.revision)}
    else
      false -> {:error, :binding_mismatch}
      {:error, reason} -> {:error, reason}
    end
  end

  defp target(s, %{"folder_id" => id, "agent" => v}) do
    with {:ok, %{approved: true} = folder} <- catalog(s, {:folder, s, id}),
         {:ok, %{folder_id: ^id} = task} <- Folders.folder(folder.cwd, s, s.opts) do
      {:ok,
       Map.merge(task, %{
         agent: v,
         native_id: nil,
         folder_revision: folder.revision
       })}
    else
      {:ok, _} -> {:error, :access_required}
      {:error, reason} -> {:error, reason}
    end
  end

  defp between_turns(%{holder: "managed"}), do: {:error, :turn_active}
  defp between_turns(_task), do: :ok

  @doc """
  The CLI's login on the same worker and profile used to prepare the
  launch: whatever account it is signed in to runs it. Codex's last ready
  answer stands while its sign-in file is unchanged (`AccountCheck`); every
  other login is checked now. What a check found is recorded as the Index
  records its own (`{:login, ...}`), so a switch no sign-in file shows, such
  as Claude Code's in the macOS keychain, still moves the sign-in alert to
  the account signed in now. A kept answer was recorded by its own check and
  is no new evidence, so it withdraws no alert.
  """
  @spec account(map(), map()) :: {:ok, map(), keyword()} | {:error, term()}
  def account(%{opts: options} = s, %{agent: agent}) when is_binary(agent) and is_list(options) do
    opts = vendor_opts(s)

    case AccountCheck.current({s.home, s.owner, agent}, opts, options) do
      {:kept, login} -> {:ok, login, opts}
      {:asked, found} -> with :ok <- record_login(s, agent, found), do: signed_in(found, opts)
    end
  end

  defp signed_in(%{ready: true} = login, opts), do: {:ok, login, opts}
  defp signed_in(%{ready: false, state: state}, _opts), do: {:error, refusal(state)}
  defp signed_in({:error, reason}, _opts), do: {:error, reason}

  defp record_login(s, agent, %{} = found) do
    case catalog(s, {:login, %{home: s.home, owner: s.owner, vendor: agent}, found}) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp record_login(_s, _agent, {:error, _}), do: :ok

  # A check state with no operation word of its own reads as what it means
  # for a launch: a CLI that failed its check could not start, and one that
  # is gone is unavailable.
  defp refusal(:unverified), do: :launch_failed
  defp refusal(:missing), do: :cli_unavailable
  defp refusal(state), do: state

  # The model list read here, for every options page, Send and review,
  # records its names (`Store.ModelLabels`) before anything reads them, so
  # every page after names those models in the CLI's own words. Sessions
  # whose rows that changed are read again by the apps showing the list.
  defp look(s, t) do
    with :ok <- ConfigReview.before_launch(s, t),
         {:ok, files} <- VendorConfig.project(t.root, t.cwd),
         {:ok, login, opts} <- account(s, t),
         {:ok, host} <- agent_facts(s, t, {login, Protocol.digest(files)}, opts),
         {:ok, named} <- catalog(s, {:model_labels, t.agent, ModelLabels.entries(host.models)}),
         :ok <- renamed(s, named),
         {:ok, {pref, rev}} <- catalog(s, {:preference, s, t.agent}) do
      {:ok, Map.put(build(s, t, host, pref, rev, files), :login, login[:account_id])}
    end
  end

  defp renamed(_s, 0), do: :ok
  defp renamed(s, _sessions), do: Activity.announce(s, {:coding_index, s.executor_id})

  # A session Fermix keeps loaded runs its next turn in the process these
  # facts describe, so no settings probe starts another one, but only while
  # the project's settings and the CLI's account are the ones it loaded
  # with: a Send on any other unloads it and loads afresh (`Execution`), so
  # the facts that key the options are the ones that load reads.
  defp agent_facts(s, t, {login, fingerprint}, opts) do
    account = login[:account_id]

    case Live.loaded(s, t) do
      %{host: %{} = host, fingerprint: ^fingerprint, login: ^account} ->
        {:ok, host}

      _ ->
        inspect_agent = Keyword.get(s.opts, :inspect_agent, &Provider.inspect_agent/2)
        inspect_agent.(Map.put(t, :cli_version, login[:version]), opts)
    end
  end

  defp build(s, t, host, pref, rev, files) do
    key =
      Protocol.digest(%{
        executor: s.executor_id,
        link: s.binding_revision,
        folder: t.folder_id,
        revision: t.folder_revision,
        agent: t.agent,
        version: host.version,
        binary: host.binary,
        config: host.config,
        requirements: host[:requirements],
        models: host.models,
        ultracode: host[:ultracode],
        review: get_in(t, [:review_policy, :digest]),
        preference: rev,
        session: t.native_id || t[:fork_of],
        task_revision: t[:revision],
        fingerprint: files
      })

    {source, selected} = selected(t, pref)
    settings = Permissions.describe(t, host, key, source, selected)
    models = Map.new(host.models, &model(key, &1))
    ordered = offered(t, host, key, settings)
    binding = Map.take(t, [:folder_id, :folder_revision, :agent, :task_id, :revision])
    ultracode = position(host[:ultracode], t[:ultracode])

    view =
      Map.merge(settings, %{
        binding:
          Map.merge(binding, %{executor_id: s.executor_id, binding_revision: s.binding_revision}),
        policy_revision: key,
        version: host.version,
        preference_revision: rev,
        models: ordered,
        effective_model: t[:model],
        effective_model_label: ModelLabels.label(ModelLabels.entries(host.models), t[:model])
      })

    {row, effort} = running(host.models, t)
    now = now(models, key, row, effort) |> Map.put(:ultracode, ultracode)

    %{
      view: Map.merge(view, Map.reject(now, fn {_, value} -> is_nil(value) end)),
      host: host,
      models: models,
      preserve: t[:model],
      effort: effort,
      ultracode: ultracode
    }
  end

  # The row the session runs, and the effort of that row its latest Fermix
  # turn was sent, which a Send that names no model keeps. One sent for
  # another model, which the owner has since left in the terminal, says
  # nothing of this one. Several rows can
  # run one model, as Claude Code's default row and that model's own do: the
  # one the owner picked comes first, then any but the default, whose model
  # can change.
  defp running(rows, %{model: name} = t) when is_binary(name) do
    rows = Enum.filter(rows, &runs?(&1, [name]))
    row = Enum.find(rows, &(&1.model == t[:sent_model])) || Enum.find(rows, &(not &1.default))
    row = row || List.first(rows)
    kept? = row && runs?(row, [t[:sent_model]]) && t[:sent_effort] in row.efforts
    {row, if(kept?, do: t.sent_effort)}
  end

  defp running(_rows, _t), do: {nil, nil}

  # That row and effort by the handles the menu gives them.
  defp now(_models, _key, nil, _effort), do: %{}

  defp now(models, key, row, effort) do
    {id, _} = model(key, row)
    chosen = for {handle, ^effort} <- models[id].efforts, do: handle
    %{effective_model_id: id, effective_effort_id: List.first(chosen)}
  end

  # Each row as the menu draws it, with the permissions it allows. A row
  # goes under More models (`overflow`) only when its vendor puts it there
  # (`ClaudeHost.models/1`, `Provider.codex_overflow/1`) and it is none of
  # the rows a Send runs on: the default row, the model the CLI's own
  # settings run when none is picked, and the model the session runs.
  # Those two may name a row by its own id or, for Claude Code, by the id
  # it resolves to.
  defp offered(t, host, key, settings) do
    current = Enum.reject([t[:model], host.default_model], &is_nil/1)

    for row <- host.models do
      {id, entry} = model(key, row)

      permissions =
        for choice <- settings.permissions,
            Permissions.eligible?(host, choice.values, row.model),
            do: choice.id

      efforts = for {handle, name} <- entry.efforts, do: %{id: handle, name: effort_word(name)}
      overflow = row.overflow and not row.default and not runs?(row, current)

      entry
      |> Map.delete(:model)
      |> Map.merge(%{id: id, efforts: efforts, permission_ids: permissions, overflow: overflow})
    end
  end

  defp runs?(row, current), do: row.model in current or row[:resolved] in current

  defp selected(%{native_id: nil, fork_of: native} = t, pref) when is_binary(native),
    do: selected(%{t | native_id: native}, pref)

  defp selected(%{native_id: native} = t, _) when is_binary(native) do
    values = Map.take(t[:effective] || %{}, ~w(approval reviewer sandbox mode))
    {"session", if(map_size(values) > 0, do: values)}
  end

  defp selected(_, pref) when map_size(pref) == 0, do: {"host", %{}}
  defp selected(_, pref), do: {"preference", pref}

  # Each effort as its handle and the vendor's own effort, the one the CLI is sent.
  defp model(key, row) do
    id = Protocol.digest(%{revision: key, model: row.model})
    efforts = for name <- row.efforts, do: {Protocol.digest(%{id: id, effort: name}), name}
    {id, %{model: row.model, label: row.label, efforts: efforts, default: row.default}}
  end

  defp effort_word(effort) do
    Map.get_lazy(@effort_words, effort, fn ->
      {first, rest} = String.split_at(effort, 1)
      String.upcase(first) <> rest
    end)
  end

  defp catalog(s, op), do: MachineStore.operation({:catalog, op}, server: s.store)
end
