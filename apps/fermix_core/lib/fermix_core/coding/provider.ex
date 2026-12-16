defmodule FermixCore.Coding.Provider do
  @moduledoc """
  Native capability discovery and executable construction. User-selected
  handles have already been resolved against the current account and
  project. There is no generic command operation on either app contract.
  """
  alias FermixCoding.Claude
  alias FermixCore.Coding.ClaudeHost
  alias FermixCore.Coding.CodexRPC
  alias FermixCore.Coding.Native
  alias FermixCore.Harness.Vendors

  @spec inspect_agent(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def inspect_agent(task, opts) when is_map(task) and is_list(opts) do
    with {:ok, exe} <- Vendors.binary(task.agent, opts),
         {:ok, version} <- version(task.agent, exe, opts),
         {:ok, info} <- probe(task, exe, opts) do
      {:ok, Map.merge(info, %{version: version, binary: exe})}
    end
  end

  defp version(agent, exe, opts) do
    with {:ok, spec} <- Native.setup(agent, exe, ["--version"], opts),
         {:ok, %{exit: 0, stdout: output, truncated?: false}} <- Native.run(spec, opts),
         [version] <- Regex.run(~r/\b\d+\.\d+\.\d+\b/, output) do
      supported(agent, version)
    else
      _ -> {:error, :unverified_cli}
    end
  end

  defp supported("codex", "0.177." <> _ = v), do: {:ok, v}

  defp supported("claude", v) do
    if Claude.supported?(v), do: {:ok, v}, else: {:error, :unsupported_cli}
  end

  defp supported(_, _), do: {:error, :unsupported_cli}

  defp probe(%{agent: "claude"} = task, exe, opts), do: ClaudeHost.probe(task, exe, opts)

  defp probe(%{agent: "codex"} = task, exe, opts) do
    with {:ok, conn} <- CodexRPC.open(exe, opts) do
      try do
        codex_info(conn, %{task | cwd: Keyword.get(opts, :probe_dir, task.cwd)})
      after
        CodexRPC.close(conn)
      end
    end
  end

  defp codex_info(conn, task) do
    with {:ok, %{"config" => config}, conn} <-
           CodexRPC.call(conn, 2, "config/read", %{cwd: task.cwd, includeLayers: false}),
         {:ok, models} <- models(conn, nil, 5, []),
         :ok <- session(conn, task) do
      values =
        Map.take(
          config,
          ~w(approval_policy approvals_reviewer sandbox_mode model_provider model model_reasoning_effort sandbox_workspace_write)
        )

      {:ok, %{models: models, default_model: config["model"], config: values}}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unverified_cli}
    end
  end

  defp models(_, _, 0, _), do: {:error, :model_limit}

  defp models(conn, cursor, left, prior) do
    args = %{limit: 50, includeHidden: false, cursor: cursor}

    case CodexRPC.call(conn, 10 + left, "model/list", args) do
      {:ok, %{"data" => rows} = page, next} when is_list(rows) and length(rows) <= 50 ->
        options =
          for %{"model" => name, "displayName" => label} = model <- rows,
              is_binary(name) and is_binary(label),
              model["hidden"] != true,
              do: choice(model)

        all = prior ++ options

        if page["nextCursor"],
          do: models(next, page["nextCursor"], left - 1, all),
          else: {:ok, all}

      _ ->
        {:error, :models_unavailable}
    end
  end

  defp choice(model) do
    efforts =
      for %{"reasoningEffort" => value} <- model["supportedReasoningEfforts"] || [],
          is_binary(value),
          do: value

    %{
      model: model["model"],
      label: model["displayName"],
      efforts: efforts,
      default: model["isDefault"] == true
    }
  end

  defp session(_, %{native_id: nil}), do: :ok

  defp session(conn, %{native_id: id, cwd: cwd} = task) when is_binary(id) do
    query = %{currentAccountOnly: true, includedThreadIds: [id], archived: false, limit: 1}

    with {:ok, %{"data" => [%{"id" => ^id, "cwd" => ^cwd} = matched]}, next} <-
           CodexRPC.call(conn, 21, "thread/list", query),
         true <- is_nil(task[:model_provider]) or task.model_provider == matched["modelProvider"],
         {:ok, %{"thread" => %{"id" => ^id, "status" => %{"type" => state}}}, _}
         when state in ["idle", "notLoaded"] <-
           CodexRPC.call(next, 22, "thread/read", %{threadId: id, includeTurns: false}) do
      :ok
    else
      _ -> {:error, :resume_unconfirmed}
    end
  end

  @spec plan(map(), map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def plan(%{agent: "claude"} = task, host, selected, opts)
      when is_map(host) and is_map(selected) and is_list(opts),
      do: ClaudeHost.plan(task, host, selected, opts)

  def plan(%{agent: "codex"} = task, host, selected, opts)
      when is_map(host) and is_map(selected) and is_list(opts) do
    with {:ok, cli} <-
           Native.plan("codex", host.binary, ["app-server", "--listen", "stdio://"], opts) do
      attrs =
        Map.merge(selected, %{
          driver: "codex",
          cwd: task.cwd,
          model_provider: task[:model_provider]
        })

      {:ok, Native.spec(cli, attrs)}
    end
  end
end
