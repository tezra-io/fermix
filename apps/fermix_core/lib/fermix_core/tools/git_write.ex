defmodule FermixCore.Tools.GitWrite do
  @moduledoc """
  Mutating local git operations, excluding push.
  """

  @behaviour FermixCore.Capabilities.Builtin.Tool

  alias FermixCore.Capabilities.Builtin.Tool
  alias FermixCore.CommandRunner
  alias FermixCore.Computers.Capabilities.Shell
  alias FermixCore.Computers.Remote
  alias FermixCore.Sandbox
  alias FermixCore.Sandbox.OsSandbox
  alias FermixCore.Tools.GitCommand
  alias FermixCore.Tools.Support

  @commands ~w(add commit checkout pull)

  # The rev-parse preflight is a local, non-network command; a repo on a hung
  # network mount is the only way it blocks, so a short fixed ceiling is enough.
  @rev_parse_timeout_ms 10_000

  @impl true
  def name, do: "git_write"

  @impl true
  def description,
    do: "Stage, commit, checkout, or pull changes. This tool cannot push."

  @impl true
  def parameters do
    %{
      type: "object",
      required: ["command"],
      properties: %{
        repo: %{type: "string", description: "Git repository path, default current directory."},
        command: %{type: "string", description: "One of: add, commit, checkout, pull. Not push."},
        args: %{type: "array", items: %{type: "string"}, description: "Structured git args."}
      }
    }
  end

  @impl true
  def when_to_use, do: "Stage, commit, checkout, or pull local git changes; never push."

  @impl true
  def examples do
    [%{args: %{"command" => "add", "args" => ["README.md"]}, note: "stage a file"}]
  end

  @impl true
  def failure_modes do
    [
      %{tag: "unknown_command", description: "command is not in the mutating whitelist"},
      %{tag: "push_deferred", description: "this tool cannot push"},
      %{tag: "git_failed", description: "git returned a non-zero exit code"},
      %{
        tag: "file_flag_refused",
        description:
          "flags that read a file outside the authorized repository (-F, --file, " <>
            "--pathspec-from-file) are refused. Pass the commit message inline with -m"
      }
    ]
  end

  @impl true
  def requires_setup, do: nil

  @impl true
  def category, do: :git

  @impl true
  def computer_capability, do: Shell

  @impl true
  def execute(args, context) when is_map(args) and is_map(context) do
    if Remote.computer(context),
      do: Remote.run(name(), Shell, "git.write", args, context),
      else: Support.run(name(), context, fn -> do_execute(args, context) end)
  end

  @doc """
  The git command without its exec event, under the sandbox `context` names: what
  `execute/2` runs on this machine and what a computer of the home runs for
  its server (`Computers.Capabilities.Shell`).
  """
  @spec perform(map(), map()) :: {:ok, Tool.tool_result()}
  def perform(args, context) when is_map(args) and is_map(context), do: do_execute(args, context)

  defp do_execute(args, context) do
    with {:ok, command} <- Support.required_string(args, "command"),
         :ok <- validate_command(command),
         repo = Map.get(args, "repo", File.cwd!()),
         git_args = Support.optional_string_list(args, "args"),
         :ok <- GitCommand.validate(command, git_args),
         {:ok, repo_dir} <- sandbox_repo_path(repo, context),
         {:ok, repo_root} <- git_root(repo_dir, context),
         {:ok, _allowed_root} <- sandbox_repo_root(repo_root, repo_dir, context),
         {:ok, output} <- GitCommand.run(repo_dir, command, git_args, context) do
      {:ok, Tool.success(output)}
    else
      {:error, reason} -> Support.error(format_error(reason))
    end
  end

  defp sandbox_repo_path(repo, context) do
    case Sandbox.working_dir(repo, :git_write, context) do
      {:ok, repo_dir} -> {:ok, repo_dir}
      {:error, reason} -> {:error, {:repo_path_denied, reason}}
    end
  end

  defp sandbox_repo_root(repo_root, repo_dir, context) do
    case Sandbox.write_path(repo_root, :git_write, context) do
      {:ok, allowed_root} -> {:ok, allowed_root}
      {:error, reason} -> {:error, {:repo_root_denied, reason, repo_dir}}
    end
  end

  defp git_root(repo, context) do
    with {:ok, git} <- GitCommand.executable(),
         {:ok, {executable, argv}} <-
           Sandbox.confine(git, ["rev-parse", "--show-toplevel"], context) do
      executable
      |> CommandRunner.run(argv,
        cwd: repo,
        timeout_ms: @rev_parse_timeout_ms
      )
      |> translate_root()
    end
  end

  defp translate_root({:ok, %{exit: 0, stdout: root}}), do: {:ok, String.trim(root)}

  defp translate_root({:ok, %{exit: code, stdout: output}}) do
    case OsSandbox.refusal(code, output) do
      nil -> {:error, "git_failed: rev-parse exited #{code}: #{output}"}
      sentence -> {:error, sentence}
    end
  end

  defp translate_root({:error, {:timeout, _ms}}) do
    {:error, "git_failed: rev-parse timed out after #{div(@rev_parse_timeout_ms, 1000)}s"}
  end

  defp translate_root({:error, reason}) do
    {:error, "git_failed: rev-parse #{inspect(reason)}"}
  end

  defp validate_command("push") do
    {:error, "push_deferred: this tool cannot push."}
  end

  defp validate_command(command) when command in @commands, do: :ok
  defp validate_command(command), do: {:error, "unknown_command: #{command}"}

  defp format_error({:repo_path_denied, {:outside_root, path}}) do
    "Sandbox denied git_write repo path outside roots: #{path}. " <>
      Sandbox.grant_hint(path)
  end

  defp format_error({:repo_root_denied, {:outside_root, root}, repo_dir}) do
    "Sandbox denied git_write repo root outside roots: #{root} " <>
      "(resolved from input #{repo_dir}). " <> Sandbox.grant_hint(root)
  end

  defp format_error({:repo_path_denied, reason}), do: format_error(reason)
  defp format_error({:repo_root_denied, reason, _repo_dir}), do: format_error(reason)

  defp format_error({:outside_root, path}) do
    "Sandbox denied git_write outside roots: #{path}. " <>
      Sandbox.grant_hint(path)
  end

  defp format_error({:protected_path, path}),
    do: "Sandbox denied protected path: #{path}. Run: fermix sandbox explain"

  defp format_error({:blocked_root, path}),
    do: "Sandbox denied blocked root: #{path}. Run: fermix sandbox explain"

  defp format_error({:os_sandbox_unavailable, sentence}), do: sentence
  defp format_error(reason), do: reason
end
