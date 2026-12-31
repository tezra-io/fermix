defmodule FermixCore.Coding.Executor.CodexLogin do
  @moduledoc """
  Codex's own sign-in, over its app server: with a code the owner enters on OpenAI's
  page, or in the owner's browser. `Login` holds the attempt and says who may see it.

  A browser sign-in ends at an address on this computer, where Codex waits for it.
  PKCE keeps the answer that is passed on there useless to anyone else: only the
  Codex that began can redeem it.
  """

  alias FermixCore.Coding.Executor.CodexAccount
  alias FermixCore.Coding.Executor.CodexRPC
  alias FermixCore.Coding.Harness
  alias FermixCore.Harness.Vendors
  alias FermixCore.Net.HttpClient

  @url "https://auth.openai.com/codex/device"
  @start %{
    device_code: %{type: "chatgptDeviceCode"},
    browser: %{type: "chatgpt"}
  }
  # OpenAI sends the browser to one of the two ports Codex registered with it.
  @authorize %URI{scheme: "https", host: "auth.openai.com", port: 443, path: "/oauth/authorize"}
  @back ~r/\Ahttp:\/\/(127\.0\.0\.1|localhost):(1455|1457)\/auth\/callback\z/
  @last ~r/\Ahttp:\/\/(127\.0\.0\.1|localhost):\d+\/success(\?|\z)/
  @lifetime 10 * 60_000
  # The CLI ended by itself, so its code went with it and none is to cancel.
  @gone [:cli_exited, :worker_lost]

  @doc "Signs Codex in (`c:FermixCore.Coding.Harness.login/2`)."
  @spec run((Harness.challenge() -> :ok), keyword()) ::
          {:ok, Harness.account()} | {:error, atom()}
  def run(show, opts) when is_function(show, 1) and is_list(opts) do
    with {:ok, exe} <- Vendors.binary("codex", opts),
         {:ok, conn} <- CodexRPC.open(exe, Keyword.put(opts, :timeout_ms, session_ms())) do
      try do
        start_login(conn, show, opts)
      after
        CodexRPC.close(conn)
      end
    end
  end

  # The wait for the owner to approve, beside every other reply of the
  # session: the login's start and its cancel, then the account read.
  defp session_ms, do: @lifetime + CodexRPC.session_ms(2, 1)

  defp start_login(conn, show, opts) do
    method = Keyword.get(opts, :method, :device_code)

    with {:ok, response, next} <-
           CodexRPC.call(conn, 2, "account/login/start", Map.fetch!(@start, method)),
         {:ok, login, data, back} <- challenge(method, response) do
      takes = takes(back, Keyword.get(opts, :req_options, []))
      :ok = show.(%{given: data, stream: conn.stream.ref, takes: takes})
      await_login(next, login)
    else
      # This CLI, or a policy it is set up with, has no such sign-in.
      {:error, :rpc_rejected} -> {:error, :login_unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  defp challenge(:device_code, %{
         "type" => "chatgptDeviceCode",
         "verificationUrl" => @url,
         "loginId" => login,
         "userCode" => code
       })
       when is_binary(login) and byte_size(login) in 1..256 and is_binary(code) do
    if Regex.match?(~r/\A[A-Za-z0-9-]{4,32}\z/, code),
      do: {:ok, login, %{url: @url, code: code, expires_in_s: div(@lifetime, 1000)}, nil},
      else: {:error, :invalid_challenge}
  end

  defp challenge(:browser, %{"type" => "chatgpt", "authUrl" => url, "loginId" => login})
       when is_binary(login) and byte_size(login) in 1..256 and is_binary(url) and
              byte_size(url) <= 4096 do
    with {:ok, %URI{query: query} = page} when is_binary(query) <- URI.new(url),
         @authorize <- %{page | query: nil},
         %{"redirect_uri" => back, "state" => state} when byte_size(state) >= 16 <-
           URI.decode_query(query),
         [_, _host, port] <- Regex.run(@back, back) do
      data = %{method: :browser, url: url, expires_in_s: div(@lifetime, 1000)}
      {:ok, login, data, %{port: port, state: state}}
    else
      _ -> {:error, :invalid_challenge}
    end
  end

  defp challenge(_method, _other), do: {:error, :invalid_challenge}

  # OpenAI may add to the value it was given, never change it.
  defp takes(nil, _http), do: nil

  defp takes(%{port: port, state: state}, http) do
    fn query ->
      if query |> URI.decode_query() |> Map.get("state", "") |> String.starts_with?(state),
        do: {:ok, fn -> pass_on(http, "http://127.0.0.1:#{port}", query) end},
        else: {:error, :login_mismatch}
    end
  end

  # A last page of Codex's own ends a sign-in that worked, once it is asked
  # for. One that failed (200), or whose browser is sent on to a page of
  # OpenAI's, has ended by then.
  defp pass_on(http, origin, query) do
    with {:ok, %{status: 302} = sent_on} <- visit(http, origin <> "/auth/callback?" <> query),
         to = Req.Response.get_header(sent_on, "location"),
         true <- Enum.any?(to, &Regex.match?(@last, &1)),
         {:ok, %{status: 200}} <- visit(http, origin <> "/success") do
      :ok
    else
      false -> :ok
      {:ok, %{status: 200}} -> :ok
      {:ok, %{status: status}} -> {:error, "HTTP #{status}"}
      {:error, {sent, _exception}} -> {:error, sent}
    end
  end

  # Codex trades the answer for its account with OpenAI before it replies, and
  # ends the wait with the attempt.
  defp visit(http, url) do
    [url: url, headers: [connection: "close"], receive_timeout: @lifetime, decode_body: false]
    |> Keyword.merge(http)
    |> Req.new()
    |> HttpClient.request_once("Codex sign-in")
  end

  defp await_login(conn, login) do
    complete = fn
      %{
        "method" => "account/login/completed",
        "params" => %{"loginId" => ^login, "success" => true}
      } ->
        {:done, :signed_in}

      %{"method" => "account/login/completed", "params" => %{"loginId" => ^login}} ->
        {:error, :login_failed}

      _ ->
        :skip
    end

    case CodexRPC.next(conn, complete, @lifetime) do
      {:ok, :signed_in, next} -> {:ok, account(next)}
      {:error, reason} when reason in @gone -> {:error, :login_failed}
      {:error, reason} -> cancel_native(conn, login, reason)
    end
  end

  defp account(conn),
    do: CodexAccount.said(CodexRPC.call(conn, 4, "account/read", %{refreshToken: false}))

  defp cancel_native(conn, login, reason) do
    case CodexRPC.call(conn, 3, "account/login/cancel", %{loginId: login}) do
      {:ok, %{"status" => status}, _} when status in ["canceled", "notFound"] -> {:error, reason}
      _ -> {:error, :cancellation_unconfirmed}
    end
  end
end
