defmodule FermixCore.Coding.Executor.CodexAccount do
  @moduledoc """
  Whose sign-in Codex uses: what its sign-in file holds, and what its app server
  says of the account. No token and no raw answer leaves this module.
  """

  alias FermixCore.Coding.Executor.CodexRPC
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Harness

  @doc """
  The form of the sign-in a Codex `auth.json` holds, each value only tested for being
  there: ChatGPT tokens, an API key, or none.
  """
  @spec kept(Path.t()) :: :chatgpt | :api_key | :none
  def kept(auth_path) when is_binary(auth_path) do
    with {:ok, raw} <- File.read(auth_path),
         {:ok, %{} = auth} <- Jason.decode(raw) do
      form(auth)
    else
      _absent_or_unreadable -> :none
    end
  end

  defp form(%{"tokens" => %{"refresh_token" => token}}) when is_binary(token) and token != "",
    do: :chatgpt

  defp form(%{"OPENAI_API_KEY" => key}) when is_binary(key) and key != "", do: :api_key
  defp form(_auth), do: :none

  @doc "The account Codex reads for itself (`c:FermixCore.Coding.Harness.account/2`)."
  @spec ask(Path.t(), keyword()) ::
          {:ok, Harness.account()} | {:error, {String.t(), term()}}
  def ask(program, opts) when is_binary(program) and is_list(opts) do
    Native.with_manager(opts, fn worker ->
      # Its one call after initialize: account/read.
      limit = CodexRPC.session_ms(0, 1)
      session = Keyword.merge(opts, worker: worker, timeout_ms: limit, last_words: true)

      case CodexRPC.open(program, session) do
        {:ok, conn} -> read(conn)
        {:error, reason} -> {:error, {"open", reason}}
      end
    end)
  end

  # As at open, a failed exchange decides the check before its close does.
  defp read(conn) do
    result = CodexRPC.call(conn, 2, "account/read", %{refreshToken: false})

    case {result, CodexRPC.close(conn)} do
      {{:ok, _, _}, :ok} -> {:ok, said(result)}
      {{:error, reason}, _closed} -> {:error, {"account read", reason}}
      {_read, {:error, reason}} -> {:error, {"close", reason}}
    end
  end

  @doc "The account a reply to `account/read` tells of."
  @spec said(term()) :: Harness.account()
  def said({:ok, %{"account" => nil}, _}), do: :signed_out

  def said({:ok, %{"account" => %{"type" => "chatgpt"} = account} = info, _}) do
    %{
      billing: :subscription,
      user: info["userId"] || account["email"],
      workspace: account["workspaceName"],
      name: account["workspaceName"],
      email: account["email"],
      expires: nil
    }
  end

  def said({:ok, %{"account" => %{"type" => "apiKey"}}, _}),
    do: %{billing: :api, user: nil, workspace: nil, name: nil, email: nil, expires: nil}

  def said(_), do: :unverified
end
