defmodule FermixCore.Coding.Executor.AntigravityAccount do
  @moduledoc """
  Whose sign-in Antigravity uses, as `agy login --status` says. It answers in a sentence for
  people, with the account in it, so nothing it said leaves this module but that account, or
  its last words where it ended with an error.
  """

  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Harness

  @step "login --status"
  @signed_in ~r/\ASigned in as (\S+) \((.+)\)\.?\s*\z/

  @doc "The account Antigravity says it uses (`c:FermixCore.Coding.Harness.account/2`)."
  @spec ask(Path.t(), keyword()) :: {:ok, Harness.account()} | {:error, {String.t(), term()}}
  def ask(program, opts) when is_binary(program) and is_list(opts) do
    with {:ok, spec} <- Native.setup("antigravity", program, ["login", "--status"], opts),
         {:ok, %{exit: exit, stdout: said, truncated?: false}} when exit in [0, 1] <-
           Native.run(spec, opts) do
      {:ok, account(exit, said)}
    else
      {:error, reason} -> {:error, {@step, reason}}
      {:ok, ended} -> {:error, {@step, Native.unanswered(:unreadable_answer, ended)}}
    end
  end

  # Nobody signed in is that status, wherever the words for it go.
  defp account(1, _said), do: :signed_out

  defp account(0, said) do
    case Regex.run(@signed_in, said, capture: :all_but_first) do
      [account, way] -> named(account, billing(way))
      nil -> :unverified
    end
  end

  defp named(account, billing) do
    %{billing: billing, user: account, workspace: nil, name: nil, email: account, expires: nil}
  end

  # A Google account has a plan. Any other way in is one Fermix has not seen.
  defp billing("Google OAuth"), do: :subscription
  defp billing(_way), do: :unknown
end
