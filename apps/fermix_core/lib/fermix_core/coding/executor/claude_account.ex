defmodule FermixCore.Coding.Executor.ClaudeAccount do
  @moduledoc """
  Whose sign-in Claude Code uses, as `claude auth status` says. No raw answer leaves
  this module.
  """

  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Harness

  @step "auth status"

  @doc "The account Claude Code says it uses (`c:FermixCore.Coding.Harness.account/2`)."
  @spec ask(Path.t(), keyword()) ::
          {:ok, Harness.account()} | {:error, {String.t(), term()}}
  def ask(program, opts) when is_binary(program) and is_list(opts) do
    with {:ok, spec} <- Native.setup("claude", program, ["auth", "status", "--json"], opts),
         {:ok, %{exit: exit, stdout: data, truncated?: false}} when exit in [0, 1] <-
           Native.run(spec, opts),
         {:ok, %{} = info} <- Jason.decode(data) do
      {:ok, said(info, exit)}
    else
      # A decode error holds the CLI's output, which never reaches the log.
      {:error, %Jason.DecodeError{}} -> {:error, {@step, :unreadable_answer}}
      {:error, reason} -> {:error, {@step, reason}}
      _ -> {:error, {@step, :unreadable_answer}}
    end
  end

  defp said(%{"loggedIn" => false}, _), do: :signed_out

  defp said(%{"loggedIn" => true, "authMethod" => method} = info, 0) do
    %{
      billing: billing(method),
      user: info["accountUuid"] || info["email"],
      workspace: info["orgId"],
      name: info["orgName"],
      email: info["email"],
      expires: info["loginExpiresAt"]
    }
  end

  defp said(_, _), do: :unverified

  defp billing(method) when method in ["claude.ai", "oauth", "claudeAi", "subscription"],
    do: :subscription

  defp billing(method) when method in ["apiKey", "api_key", "apiKeyHelper", "console"], do: :api
  defp billing(_method), do: :unknown
end
