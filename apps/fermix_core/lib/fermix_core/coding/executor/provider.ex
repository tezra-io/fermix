defmodule FermixCore.Coding.Executor.Provider do
  @moduledoc """
  Native capability discovery and executable construction. User-selected
  handles have already been resolved against the current account and
  project. There is no generic command operation on either app contract.
  """
  require Logger

  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.CodexRPC
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Executor.SessionNote
  alias FermixCore.Coding.Executor.Sources
  alias FermixCore.Harness.Vendors

  @model_pages 5
  # The Codex probe's local calls after initialize: two config reads, then
  # the session check's thread/list and thread/read. Every model page may
  # come from the network.
  @codex_local 2 + 2
  # A version: one `-`-separated segment of a Codex model id that is digits
  # and dots, such as `6`, `6.2` or `5.6.1` (`codex_overflow/1`).
  @version_segment ~r/\A[0-9]+(?:\.[0-9]+)*\z/

  @spec inspect_agent(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def inspect_agent(%{agent: agent, cli_version: version} = task, opts)
      when agent in ~w(codex claude) and is_binary(version) and is_list(opts) do
    started = System.monotonic_time(:millisecond)

    with {:ok, exe} <- Vendors.binary(agent, opts),
         {:ok, info} <- probe(task, exe, opts) do
      {:ok, Map.merge(info, %{version: version, binary: exe})}
    else
      {:error, {step, reason}} when is_binary(step) -> failed(agent, step, reason, started)
      {:error, reason} -> {:error, reason}
    end
  end

  def inspect_agent(_, _), do: {:error, :unverified_cli}

  # One line per failed probe, at the step that failed, as an agent check
  # logs (`Host`): reasons are Fermix's own terms, never the CLI's output. A
  # fault of the CLI's reads as the CLI's; the worker's keeps its own word.
  defp failed(agent, step, reason, started) do
    word = if Host.cli_fault?(reason), do: :unverified_cli, else: reason
    ms = System.monotonic_time(:millisecond) - started
    name = if is_atom(word), do: Atom.to_string(word), else: inspect(word)

    Logger.warning(
      "Coding agent facts for #{agent} failed at #{step}: #{inspect(reason)} " <>
        "after #{ms} ms, so it reads #{name}"
    )

    {:error, word}
  end

  @doc """
  The installed release, for display. Fermix sets no version limit: the CLI is
  the user's own install and updates on its own. A failed probe keeps its own
  reason; a line without a release is `:unverified_cli`.
  """
  @spec release(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def release(agent, exe, opts)
      when agent in ~w(codex claude) and is_binary(exe) and is_list(opts) do
    with {:ok, line} <- Vendors.probe_version(agent, exe, opts),
         true <- String.valid?(line),
         [version] <- Regex.run(~r/\b\d{1,5}\.\d{1,5}\.\d{1,5}\b/, line) do
      {:ok, version}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unverified_cli}
    end
  end

  defp probe(%{agent: "claude"} = task, exe, opts), do: ClaudeHost.probe(task, exe, opts)

  defp probe(%{agent: "codex"} = task, exe, opts) do
    session = Keyword.put(opts, :timeout_ms, CodexRPC.session_ms(@codex_local, @model_pages))

    case CodexRPC.open(exe, session) do
      {:ok, conn} ->
        try do
          codex_info(conn, %{task | cwd: Keyword.get(opts, :probe_dir, task.cwd)})
        after
          CodexRPC.close(conn)
        end

      {:error, reason} ->
        {:error, {"open", reason}}
    end
  end

  defp codex_info(conn, task) do
    with {:ok, %{"config" => config}, conn} <-
           step(
             "config read",
             CodexRPC.call(conn, 2, "config/read", %{cwd: task.cwd, includeLayers: false})
           ),
         {:ok, %{"requirements" => requirements}, conn}
         when is_nil(requirements) or is_map(requirements) <-
           step("requirements read", CodexRPC.call(conn, 3, "configRequirements/read", %{})),
         {:ok, models, conn} <- models(conn, nil, @model_pages, []),
         :ok <- session(conn, task) do
      values =
        Map.take(
          config,
          ~w(approval_policy approvals_reviewer sandbox_mode model_provider model model_reasoning_effort sandbox_workspace_write)
        )

      policy =
        Map.take(
          requirements || %{},
          ~w(allowedApprovalPolicies allowedSandboxModes allowedPermissionProfiles autoReview)
        )

      {:ok,
       %{
         models: codex_overflow(models),
         default_model: config["model"],
         config: values,
         requirements: policy
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, {"settings answer", :unreadable_answer}}
    end
  end

  # A failed exchange names its step for the log (`failed/4`).
  defp step(name, {:error, reason}), do: {:error, {name, reason}}
  defp step(_name, result), do: result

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
          else: {:ok, all, next}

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

  @doc """
  Codex's model rows, each marked `overflow`, drawn under More models,
  unless it is the newest version of its line, wherever Codex lists it. A
  row's line is its id with its one version segment taken out, so
  `gpt-6.3-astra` and `gpt-6.2-astra` share the line `gpt--astra` and the
  second is overflow. Versions compare as numbers, part by part, so `6.10`
  is above `6.9`; of equal ones the first listed stays on top. An id with
  no version segment, more than one, or nothing but a version has no line,
  and is never overflow.
  """
  @spec codex_overflow([map()]) :: [map()]
  def codex_overflow(rows) when is_list(rows) do
    lined =
      Enum.with_index(rows, fn %{model: id} = row, at when is_binary(id) ->
        {row, at, line(id)}
      end)

    newest = Enum.reduce(lined, %{}, &newest/2)
    for {row, at, found} <- lined, do: Map.put(row, :overflow, older?(found, at, newest))
  end

  # Each line's newest row: its highest version, the first listed of equal ones.
  defp newest({_row, _at, nil}, lines), do: lines

  defp newest({_row, at, {line, version}}, lines) do
    case lines do
      %{^line => {best, _at}} when best >= version -> lines
      _ -> Map.put(lines, line, {version, at})
    end
  end

  defp older?(nil, _at, _lines), do: false
  defp older?({line, _version}, at, lines), do: elem(Map.fetch!(lines, line), 1) != at

  # An id's line and version, nil unless it has exactly one version segment
  # and a name beside it.
  defp line(id) do
    segments = String.split(id, "-")
    name = Enum.map_join(segments, "-", &if(version_segment?(&1), do: "", else: &1))

    with [version] <- Enum.filter(segments, &version_segment?/1),
         true <- String.trim(name, "-") != "" do
      {name, number(version)}
    else
      _ -> nil
    end
  end

  defp version_segment?(segment), do: Regex.match?(@version_segment, segment)

  # A version's parts as numbers, trailing zeros dropped so `6.0` equals
  # `6`: two such lists compare part by part.
  defp number(version) do
    version
    |> String.split(".")
    |> Enum.map(&String.to_integer/1)
    |> Enum.reverse()
    |> Enum.drop_while(&(&1 == 0))
    |> Enum.reverse()
  end

  defp session(_, %{native_id: nil}), do: :ok

  defp session(conn, %{native_id: id, cwd: cwd} = task) when is_binary(id) do
    query = Sources.codex_params(nil) |> Map.merge(%{"limit" => 1, "includedThreadIds" => [id]})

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
          steer: true,
          note: SessionNote.codex(opts),
          cwd: task.cwd,
          model_provider: task[:model_provider]
        })

      {:ok, Native.spec(cli, attrs)}
    end
  end
end
