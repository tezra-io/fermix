defmodule FermixCore.Coding.Executor.Preset do
  @moduledoc """
  Synchronous operator coding presets keep the command tool's path, argument,
  sandbox and redaction checks. They share the machine's one-shot quota and
  roots, and create neither a chat delivery nor a Code completion alert.
  """
  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Home.Cutover
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.Config
  alias FermixCore.Harness.Consent
  alias FermixCore.Harness.Env
  alias FermixCore.Harness.Identity
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Workspace
  alias FermixCore.Memory.Repo

  @spec run(map(), String.t(), [String.t()], String.t(), list(), map()) ::
          {:ok, map()} | {:error, term()}
  def run(%{name: name} = spec, exe, args, cwd, env, ctx)
      when name in ["codex", "claude_code"] and is_binary(exe) and is_list(args) and
             is_binary(cwd) and is_list(env) and is_map(ctx) do
    with :ok <- permission(args),
         {:ok, root} <- Workspace.lock_root(cwd),
         {:ok, home} <- Cutover.ensure(server: Map.get(ctx, :coding_repo, Repo)) do
      vendor = if name == "codex", do: "codex", else: "claude"

      command = %{
        id: Protocol.id(),
        vendor: vendor,
        mode: "one_shot",
        source: "preset",
        program: exe,
        argv: args,
        cwd: cwd,
        env:
          env
          |> Map.new()
          |> Map.merge(Identity.vendor_config_env(vendor))
          |> Map.merge(Env.mark()),
        timeout_ms: spec.timeout_ms,
        max_output_bytes: 1_048_576
      }

      dispatch(home, root, command, Map.get(ctx, :coding_worker, WorkerManager))
    end
  end

  defp permission(args) do
    cond do
      not Config.enabled?() -> {:error, :disabled}
      Enum.any?(args, &resume_flag?/1) -> {:error, :resume_not_owned}
      true -> Consent.ensure_approved()
    end
  end

  defp resume_flag?(value),
    do:
      value in ["resume", "fork", "-c", "-r"] or
        String.starts_with?(value, ["--resume", "--continue", "--session-id", "--fork-session"])

  defp dispatch(home, root, cmd, worker) do
    id = cmd.id
    lease = %{holder: id, generation: id, store: home.store}

    claim = %{
      actor: "preset",
      source: :one_shot,
      action: "preset",
      roots: [root],
      home: home.home,
      request_id: id,
      holder: id,
      generation: id,
      expected_rev: 0,
      limit: Config.max_active(),
      digest: Protocol.digest(Map.take(cmd, [:vendor, :cwd, :argv]))
    }

    with {:ok, :clear, _compared} <- ConfigReview.check(home.store, root),
         {:ok, {:new, ^id}} <- MachineStore.operation({:reserve, claim}, server: home.store) do
      result = Native.run(Map.put(cmd, :lease, lease), worker: worker)

      with {:ok, _} <- MachineStore.operation({:finish_preset, id, id}, server: home.store),
           do: result
    else
      {:ok, :changed, _compared} -> {:error, :vendor_config_changed}
      {:error, reason} -> {:error, reason}
    end
  end
end
