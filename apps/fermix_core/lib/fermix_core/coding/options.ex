defmodule FermixCore.Coding.Options do
  @moduledoc """
  Owner-visible native choices. Each choice belongs to one host, account,
  approved folder and configuration revision. A preference is a local
  setting. A draft override never writes provider or Fermix configuration.
  """
  alias FermixCore.Coding.Folders
  alias FermixCore.Coding.Host
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Provider
  alias FermixCore.Coding.ReviewPolicy
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig

  @spec describe(map(), map()) :: {:ok, map()} | {:error, term()}
  def describe(s, req) when is_map(s) and is_map(req) do
    with {:ok, task} <- target(s, req),
         {:ok, info} <- look(s, task) do
      {:ok, info.view}
    end
  end

  @spec reviewer(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def reviewer(s, task, req) when is_map(s) and is_map(task) and is_map(req) do
    opts = vendor_opts(s)

    with {:ok, policy} <- ReviewPolicy.settings(req["agent"], opts),
         {:ok, folder} <- catalog(s, {:folder, s, task.folder_id}) do
      target =
        Map.merge(task, %{
          agent: req["agent"],
          account_id: req["account_id"] || req["reviewer_id"],
          folder_revision: folder.revision,
          native_id: nil,
          model_provider: nil,
          model: nil,
          effective: nil,
          review_policy: policy
        })

      ReviewPolicy.isolated(policy, opts, &inspect_reviewer(s, target, &1))
    end
  end

  defp inspect_reviewer(s, target, safe) do
    scoped = %{s | opts: Keyword.put(s.opts, :vendor_opts, safe)}

    with {:ok, info} <- look(scoped, target),
         do: {:ok, Map.merge(info, %{policy: target.review_policy, target: target})}
  end

  @spec review_program(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def review_program(s, info, req) when is_map(s) and is_map(info) and is_map(req) do
    with :ok <- fresh(info.view, req),
         {:ok, model, effort} <- selection(info, req) do
      fields = %{
        permissions: info.policy.permissions,
        model: model,
        effort: effort,
        mode_id: "review"
      }

      with {:ok, plan} <- Provider.plan(info.target, info.host, fields, vendor_opts(s)) do
        {:ok, Map.merge(plan, %{argv: plan.argv ++ info.policy.flags, review: true})}
      end
    end
  end

  @spec save(map(), map()) :: {:ok, map()} | {:error, term()}
  def save(s, req) when is_map(s) and is_map(req) do
    with {:ok, t} <- target(s, req),
         {:ok, info} <- look(s, t),
         :ok <- fresh(info.view, req),
         {:ok, p} <- permission(info.view, req["permission_id"]) do
      catalog(s, {:save_preference, s, t.agent, t.account_id, req["expected_rev"], p})
    end
  end

  @spec prepare(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def prepare(t, req, s) when is_map(t) and is_map(req) and is_map(s) do
    with {:ok, info} <- look(s, t),
         :ok <- fresh(info.view, req),
         {:ok, p} <- permission(info.view, req["permission_id"]),
         {:ok, model, effort} <- selection(info, req) do
      selected = %{
        permissions: p,
        model: model,
        effort: effort,
        mode_id: p["mode"] || p["sandbox"]
      }

      Provider.plan(t, info.host, selected, vendor_opts(s))
    end
  end

  defp vendor_opts(s) do
    vendor = Keyword.get(s.opts, :vendor_opts, [])
    Keyword.merge(vendor, Keyword.take(s.opts, [:worker]))
  end

  defp fresh(view, req) do
    if view.policy_revision == req["policy_revision"], do: :ok, else: {:error, :stale_options}
  end

  defp permission(%{selected: p}, nil) when is_map(p), do: {:ok, p}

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
  defp selection(info, _), do: {:ok, info.preserve, nil}

  defp effort(_, nil), do: {:ok, nil}

  defp effort(options, id) do
    case Enum.find(options, &(&1.id == id)) do
      %{name: value} -> {:ok, value}
      nil -> {:error, :invalid_effort}
    end
  end

  defp target(s, %{"task_id" => id} = req) do
    with {:ok, task} <- catalog(s, {:open, s, id}),
         true <-
           task.agent == req["agent"] and task.account_id == req["account_id"] and
             task.folder_id == req["folder_id"],
         true <- task.holder not in ["external", "managed"],
         :ok <- Folders.recheck(task, s, s.opts),
         {:ok, folder} <- catalog(s, {:folder, s, task.folder_id}) do
      {:ok, Map.put(task, :folder_revision, folder.revision)}
    else
      false -> {:error, :binding_mismatch}
      {:error, reason} -> {:error, reason}
    end
  end

  defp target(s, %{"folder_id" => id, "agent" => v, "account_id" => account}) do
    with {:ok, %{approved: true} = folder} <- catalog(s, {:folder, s, id}),
         {:ok, %{folder_id: ^id} = task} <- Folders.folder(folder.cwd, s, s.opts) do
      {:ok,
       Map.merge(task, %{
         agent: v,
         account_id: account,
         native_id: nil,
         folder_revision: folder.revision
       })}
    else
      {:ok, _} -> {:error, :access_required}
      {:error, reason} -> {:error, reason}
    end
  end

  defp look(s, t) do
    inspect_agent = Keyword.get(s.opts, :inspect_agent, &Provider.inspect_agent/2)
    check = Keyword.get(s.opts, :check, &Host.check/2)
    opts = Keyword.put(vendor_opts(s), :expected_account, t.account_id)

    with %{ready: true, account_id: id} = login when id == t.account_id <- check.(t.agent, opts),
         {:ok, host} <- inspect_agent.(Map.put(t, :cli_version, login[:version]), opts),
         {:ok, {pref, rev}} <- catalog(s, {:preference, s, t.agent, t.account_id}) do
      {:ok, build(s, t, host, pref, rev)}
    else
      {:error, reason} -> {:error, reason}
      %{ready: false, state: reason} -> {:error, reason}
      _ -> {:error, :account_changed}
    end
  end

  defp build(s, t, host, pref, rev) do
    key =
      Protocol.digest(%{
        executor: s.executor_id,
        link: s.binding_revision,
        account: t.account_id,
        folder: t.folder_id,
        revision: t.folder_revision,
        agent: t.agent,
        version: host.version,
        binary: host.binary,
        config: host.config,
        review: get_in(t, [:review_policy, :digest]),
        preference: rev,
        session: t.native_id,
        task_revision: t[:revision],
        fingerprint: VendorConfig.fingerprint([t.root], t.cwd)
      })

    permissions = choices(t.agent, host) |> Enum.map(&option(key, &1))
    {source, selected} = selected(t, pref)
    models = Map.new(host.models, &model(key, &1))

    ordered =
      for row <- host.models do
        {id, entry} = model(key, row)
        entry |> Map.delete(:model) |> Map.put(:id, id)
      end

    view = %{
      policy_revision: key,
      version: host.version,
      preference_revision: rev,
      permissions: permissions,
      selected: selected,
      source: source,
      models: ordered,
      effective: t[:effective],
      effective_model: t[:model]
    }

    %{view: view, host: host, models: models, preserve: t[:model]}
  end

  defp selected(%{native_id: native} = t, _) when is_binary(native) do
    values = Map.take(t[:effective] || %{}, ~w(approval reviewer sandbox mode))
    {"session", values}
  end

  defp selected(_, pref) when map_size(pref) == 0, do: {"host", %{}}
  defp selected(_, pref), do: {"preference", pref}

  defp choices("codex", host) do
    reviewers =
      if host.config["approvals_reviewer"] == "auto_review",
        do: ["user", "auto_review"],
        else: ["user"]

    allowed =
      for sandbox <- ["read-only", "workspace-write"], reviewer <- reviewers do
        %{"sandbox" => sandbox, "reviewer" => reviewer, "approval" => "on-request"}
      end

    [%{} | allowed]
  end

  defp choices("claude", host) do
    modes = if host.auto, do: ~w(manual acceptEdits auto plan), else: ~w(manual acceptEdits plan)
    [%{} | Enum.map(modes, &%{"mode" => &1})]
  end

  defp choices(_, _), do: []

  defp option(key, values) do
    %{
      id: Protocol.digest(%{key: key, permission: values}),
      values: values,
      source: if(map_size(values) == 0, do: "host", else: "native")
    }
  end

  defp model(key, row) do
    id = Protocol.digest(%{revision: key, model: row.model})

    efforts =
      for name <- row.efforts, do: %{id: Protocol.digest(%{id: id, effort: name}), name: name}

    {id, %{model: row.model, label: row.label, efforts: efforts, default: row.default}}
  end

  defp catalog(s, op), do: MachineStore.operation({:catalog, op}, server: s.store)
end
