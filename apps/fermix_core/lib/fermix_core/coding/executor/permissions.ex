defmodule FermixCore.Coding.Executor.Permissions do
  @moduledoc """
  Provider-specific choices for one checked installation. A field describes
  part of a choice. Only a complete, opaque choice ID can select it. The
  driver's reply is the only authority for what actually took effect.
  """
  alias FermixCore.Coding.Protocol

  @fields %{
    "codex" => [
      {"sandbox", "Access"},
      {"approval", "Approvals"},
      {"reviewer", "Reviewer"},
      {"network", "Network access"}
    ],
    "claude" => [{"mode", "Mode"}, {"bash_sandbox", "Bash sandbox"}]
  }
  @labels %{
    "manual" => "Manual",
    "acceptEdits" => "Accept edits",
    "plan" => "Plan",
    "auto" => "Auto",
    "read-only" => "Read-only",
    "workspace-write" => "Workspace write",
    "on-request" => "On request",
    "user" => "You",
    "auto_review" => "Auto-review",
    "untrusted" => "Untrusted commands",
    # What only another app may run a session with.
    "danger-full-access" => "Full access",
    "never" => "Never",
    "on-failure" => "On failure",
    "bypassPermissions" => "Bypass permissions",
    "dontAsk" => "Don't ask",
    "custom" => "Custom"
  }

  # Codex's approvals that put a request to a reviewer.
  @asking ~w(on-request untrusted on-failure custom)

  @spec describe(map(), map(), String.t(), String.t(), map() | nil) :: map()
  def describe(t, host, key, source, selected)
      when is_map(t) and is_map(host) and is_binary(key) do
    reported = reported(t.agent, host.config)
    entries = choices(t.agent, host, reported)
    permissions = Enum.map(entries, &choice(key, &1))
    picked = Enum.find(permissions, &(&1.values == selected))

    fields =
      for {name, label} <- Map.fetch!(@fields, t.agent) do
        field(name, label, permissions, reported, selected, t[:effective])
      end

    %{
      permissions: permissions,
      permission_fields: fields,
      host: reported,
      selected: selected,
      selected_permission_id: picked && picked.id,
      source: source,
      effective: t[:effective]
    }
  end

  @doc """
  The choice here that is what another app runs a session with
  (`ObservedPolicy`), nil where none is or it is not known. A choice says nothing
  of the network, which Codex takes from its owner's settings: one that would
  bring it where that app is not known to have it is another choice.
  """
  @spec offered(String.t(), map(), map() | nil) :: map() | nil
  def offered(agent, host, nil) when is_binary(agent) and is_map(host), do: nil

  def offered(agent, host, ran) when is_binary(agent) and is_map(host) and is_map(ran) do
    choices = choices(agent, host, reported(agent, host.config))

    Enum.find(choices, fn choice ->
      choice != %{} and choice == Map.take(ran, Map.keys(choice)) and
        (ran["network"] == true or not networked?(choice, host.config))
    end)
  end

  defp networked?(%{"sandbox" => "workspace-write"}, config),
    do: get_in(config, ["sandbox_workspace_write", "network_access"]) == true

  defp networked?(_choice, _config), do: false

  @doc """
  What another app runs a session with (`ObservedPolicy`), in the words the
  choices here have, and in the agent's own where they have none. Values that
  are not known, nil, have a label that says so and no fields.
  """
  @spec observed(String.t(), %{String.t() => String.t() | boolean() | nil} | nil) :: map()
  def observed(agent, nil) when is_binary(agent), do: %{label: "Not known", fields: []}

  def observed(agent, values) when is_binary(agent) and is_map(values) do
    fields =
      for {key, label} <- Map.fetch!(@fields, agent), value = shown(values[key]) do
        %{id: key, label: label, value: value}
      end

    %{label: observed_label(values), fields: fields}
  end

  defp observed_label(%{"mode" => mode}), do: shown(mode)
  defp observed_label(%{"sandbox" => access} = values), do: shown(access) <> asks(values)

  # Who is asked is named only where the approval is known to ask someone.
  defp asks(%{"approval" => "never"}), do: " · Never asks"

  defp asks(%{"approval" => how, "reviewer" => who}) when how in @asking,
    do: if(who, do: " · " <> shown(who), else: "")

  defp asks(%{"approval" => how}) when is_binary(how), do: " · " <> shown(how)
  defp asks(_unsaid), do: ""

  defp shown(nil), do: nil
  defp shown(true), do: "On"
  defp shown(false), do: "Off"
  defp shown(word), do: Map.get(@labels, word, word)

  defp reported("claude", config), do: Map.take(config, ~w(mode bash_sandbox))

  defp reported("codex", c) do
    network =
      if c["sandbox_mode"] == "workspace-write",
        do: get_in(c, ["sandbox_workspace_write", "network_access"])

    %{
      "sandbox" => text(c["sandbox_mode"]),
      "approval" => text(c["approval_policy"]),
      "reviewer" => text(c["approvals_reviewer"]),
      "network" => network
    }
  end

  defp text(nil), do: nil
  defp text(value) when is_binary(value) and byte_size(value) <= 48, do: value
  defp text(_), do: "custom"

  defp field(key, label, permissions, reported, selected, effective) do
    choices =
      permissions
      |> Enum.filter(&Map.has_key?(&1.values, key))
      |> Enum.group_by(& &1.values[key], & &1.id)
      |> Enum.sort()
      |> Enum.map(fn {value, ids} ->
        %{value: value, label: Map.fetch!(@labels, value), permission_ids: ids}
      end)

    reason = reason(key, choices)

    %{
      id: key,
      label: label,
      choices: choices,
      applicability: "next_turn",
      editable: is_nil(reason),
      reason: reason,
      requested: selected[key],
      reported: reported[key],
      effective: effective[key]
    }
  end

  defp reason(key, _) when key in ["network", "bash_sandbox"], do: "reported_by_provider"
  defp reason(_, []), do: "not_available"
  defp reason("sandbox", [_]), do: "managed_policy"
  defp reason(_, [_]), do: "single_choice"
  defp reason(_, _), do: nil

  defp choices("codex", host, reported) do
    policy = Map.get(host, :requirements, %{})

    allowed =
      for sandbox <- ~w(read-only workspace-write),
          reviewer <- reviewers(host, policy),
          is_nil(policy["allowedPermissionProfiles"]),
          permits?(policy["allowedSandboxModes"], sandbox),
          permits?(policy["allowedApprovalPolicies"], "on-request") do
        %{"sandbox" => sandbox, "reviewer" => reviewer, "approval" => "on-request"}
      end

    if compatible?(reported, policy), do: [%{} | allowed], else: allowed
  end

  defp choices("claude", host, _) do
    modes = if host.auto, do: ~w(manual acceptEdits auto plan), else: ~w(manual acceptEdits plan)
    [%{} | Enum.map(modes, &%{"mode" => &1})]
  end

  defp compatible?(c, policy) do
    s = c["sandbox"]
    a = c["approval"]

    s in [nil, "read-only", "workspace-write"] and a in [nil, "on-request", "untrusted"] and
      c["reviewer"] in [nil, "user", "auto_review"] and
      permits?(policy["allowedSandboxModes"], s) and
      permits?(policy["allowedApprovalPolicies"], a)
  end

  defp permits?(nil, _), do: true
  defp permits?(allowed, value) when is_list(allowed), do: value in allowed
  defp permits?(_, _), do: false

  defp reviewers(host, p) do
    if host.config["approvals_reviewer"] == "auto_review" or mandatory(p) != [],
      do: ["user", "auto_review"],
      else: ["user"]
  end

  defp mandatory(policy), do: get_in(policy, ["autoReview", "requiredOnModels"]) || []

  defp choice(key, values) do
    id = Protocol.digest(%{key: key, permission: values})

    %{
      id: id,
      values: values,
      label: label(values),
      source: if(values == %{}, do: "host", else: "native")
    }
  end

  defp label(%{"mode" => mode}), do: Map.fetch!(@labels, mode)

  defp label(%{"sandbox" => access, "reviewer" => who}),
    do: @labels[access] <> " · " <> @labels[who]

  defp label(_), do: "Use host settings"

  @spec eligible?(map(), map(), String.t() | nil) :: boolean()
  def eligible?(%{config: config, models: models} = host, permission, model)
      when is_map(permission) do
    current = model || host.default_model
    required = mandatory(Map.get(host, :requirements, %{}))

    cond do
      (permission["mode"] || config["mode"]) == "auto" ->
        supports_auto?(host, models, current)

      current in required ->
        (permission["reviewer"] || config["approvals_reviewer"]) == "auto_review"

      permission["reviewer"] == "auto_review" ->
        config["approvals_reviewer"] == "auto_review"

      true ->
        true
    end
  end

  defp supports_auto?(host, models, selected) do
    row = Enum.find(models, &(&1.model == selected or &1[:resolved] == selected))
    if row, do: Map.get(row, :auto, host.auto), else: false
  end
end
