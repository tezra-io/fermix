defmodule FermixCore.Sandbox.CommandTool do
  @moduledoc """
  Executor for operator-declared local command capabilities.
  """

  alias FermixCore.Capabilities.Builtin.Tool
  alias FermixCore.Coding.Executor.Preset
  alias FermixCore.CommandRunner
  alias FermixCore.Sandbox
  alias FermixCore.Sandbox.Config
  alias FermixCore.Sandbox.Env
  alias FermixCore.Sandbox.Mode
  alias FermixCore.Sandbox.OsSandbox
  alias FermixCore.Tools.Telemetry, as: ToolTelemetry

  # `Env.apply_session_env/2` below is the client-session overlay
  # (MILESTONE_29_ACP_AGENT_SURFACE §8.3), shared with `Sandbox.shell_plan/3` —
  # the two sandbox exec paths that run a command on behalf of a turn. The
  # `pass_env` values are scrubbed from what the model sees (M45 §4.7).
  @spec execute(map(), map(), Config.command_spec()) :: {:ok, Tool.tool_result()}
  def execute(args, context, spec) when is_map(args) and is_map(context) and is_map(spec) do
    config = config_from(context)

    with {:ok, prompt} <- required_prompt(args),
         {:ok, extra_args} <- optional_args(args),
         {:ok, policy_env} <- Env.build_command(config, spec.pass_env),
         secrets = Env.values_for(policy_env, spec.pass_env),
         env =
           policy_env
           |> OsSandbox.with_cache_env(config, Map.get(context, :os_sandbox, []))
           |> Env.apply_session_env(Map.get(context, :session_env)),
         {:ok, cwd} <- working_dir(config, context),
         argv = spec.args ++ extra_args ++ [prompt],
         {:ok, output} <-
           run_command(spec, argv, {cwd, env}, secrets, sandbox_context(context, config)) do
      {:ok, Tool.success(output)}
    else
      {:error, reason} -> {:ok, Tool.error(format_error(reason))}
    end
  end

  defp required_prompt(%{"prompt" => prompt}) when is_binary(prompt) and prompt != "",
    do: {:ok, prompt}

  defp required_prompt(_args), do: {:error, "Missing required parameter: prompt"}

  defp optional_args(%{"args" => args}) when is_list(args) do
    if Enum.all?(args, &is_binary/1), do: {:ok, args}, else: {:error, "args must be strings"}
  end

  defp optional_args(_args), do: {:ok, []}

  defp working_dir(config, context) do
    dir = Mode.default_working_dir(config)
    request = %{operation: :command_capability, working_dir: dir}

    with true <- File.dir?(dir),
         :allow <- Sandbox.enforce(:exec, request, sandbox_context(context, config)) do
      {:ok, dir}
    else
      false -> {:error, {:missing_working_dir, dir}}
      {:deny, reason} -> {:error, reason}
    end
  end

  # The env list is the child's whole environment (`env_mode: :replace`), so no
  # value travels as argv. Output is scrubbed here, before it becomes any
  # message the model reads.
  defp run_command(spec, argv, {cwd, env}, secrets, context) do
    with {:ok, executable} <- resolve_command(spec.command, env),
         {:ok, {executable, argv}} <- confine(spec, executable, argv, context) do
      case dispatch(spec, executable, argv, cwd, env, context) do
        {:ok, %{exit: 0, stdout: output}} ->
          {:ok, ToolTelemetry.redact(output, secrets)}

        {:ok, %{exit: code, stdout: output}} ->
          failed(code, ToolTelemetry.redact(output, secrets))

        {:error, {:timeout, ms}} ->
          {:error, {:command_timeout, ms}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp dispatch(%{confined?: false, name: name} = spec, executable, argv, cwd, env, context)
       when name in ["codex", "claude_code"] do
    Preset.run(spec, executable, argv, cwd, env, context)
  end

  defp dispatch(spec, executable, argv, cwd, env, _context) do
    CommandRunner.run(executable, argv,
      cwd: cwd,
      timeout_ms: spec.timeout_ms,
      env: env,
      env_mode: :replace
    )
  end

  # The kernel sandbox refusing to start the command is not the command failing.
  defp failed(code, output) do
    case OsSandbox.refusal(code, output) do
      nil -> {:error, {:command_failed, code, output}}
      sentence -> {:error, {:os_sandbox_unavailable, sentence}}
    end
  end

  # Native coding permissions apply after the existing working directory
  # and environment checks. Other commands retain their OS sandbox.
  defp confine(%{confined?: false}, executable, argv, _context), do: {:ok, {executable, argv}}
  # The command's policy roots take no request folder (`working_dir/2`), so the
  # kernel's take none either.
  defp confine(_spec, executable, argv, context),
    do: Sandbox.confine(executable, argv, Map.delete(context, :cwd))

  # Searched on the child's own PATH, the lookup `env` made when it exec'd the
  # command, so an overlay PATH (an ACP session's) still decides what runs.
  defp resolve_command(command, env) do
    path =
      case List.keyfind(env, "PATH", 0) do
        {"PATH", value} -> value
        nil -> ""
      end

    case :os.find_executable(String.to_charlist(command), String.to_charlist(path)) do
      false -> {:error, {:command_not_found, command}}
      found -> {:ok, List.to_string(found)}
    end
  end

  defp sandbox_context(context, config), do: Map.put(context, :sandbox_config, config)
  defp config_from(%{sandbox_config: config}), do: Config.normalize(config)
  defp config_from(_context), do: Config.current()

  defp format_error({:command_failed, code, output}),
    do: "Command failed (exit code #{code}):\n#{output}"

  defp format_error({:command_timeout, timeout}), do: "Command timed out after #{timeout}ms"

  defp format_error({:command_not_found, command}),
    do: "Command not found on the command's PATH: #{command}"

  defp format_error({:missing_working_dir, dir}), do: "Working directory does not exist: #{dir}"
  defp format_error({:os_sandbox_unavailable, sentence}), do: sentence

  defp format_error({:outside_root, path}),
    do:
      "Sandbox denied command capability working_dir outside roots: #{path}. " <>
        Sandbox.grant_hint(path)

  defp format_error({:protected_path, path}),
    do: "Sandbox denied protected path: #{path}. Run: fermix sandbox explain"

  defp format_error({:blocked_root, path}),
    do: "Sandbox denied blocked root: #{path}. Run: fermix sandbox explain"

  defp format_error({:env_not_allowed, _name} = reason), do: Env.format_error(reason)
  defp format_error({:env_denied, _name} = reason), do: Env.format_error(reason)
  defp format_error({:missing_env, _name} = reason), do: Env.format_error(reason)

  defp format_error({:env_command_failed, _command, _code, _output} = reason),
    do: Env.format_error(reason)

  defp format_error({:env_command_timeout, _command, _timeout} = reason),
    do: Env.format_error(reason)

  defp format_error(:env_command_output_too_large),
    do: Env.format_error(:env_command_output_too_large)

  defp format_error(:empty_env_command_output), do: Env.format_error(:empty_env_command_output)

  defp format_error(:env_command_output_not_single_value),
    do: Env.format_error(:env_command_output_not_single_value)

  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: "Command capability failed: #{inspect(reason)}"
end
