defmodule FermixCore.Auth.RefreshClient do
  @moduledoc """
  Bare HTTP refresh against OAuth token endpoints.

  Keeps every OAuth provider's refresh request in one place: the provider an
  `Auth.OAuthProvider` describes names the endpoint, the client and any extra
  refresh fields.

  **Time bound.** A refresh runs under its profile's lock
  (`FermixCore.Auth.Store.with_profile_lock/3`), which another refresher breaks
  once its mtime is 135 s old by the wall clock, so a live refresh must finish
  sooner (a sleep or clock step mid-refresh can still make it look stale). Each
  request sets its own bounds instead of Mint's 30 s connect default: pool 5 s,
  connect 10 s, receive 15 s, and no Req retry (`request_bounds/0`); a request
  whose answer timed out then spends up to 5 s closing its connection. Three
  35 s attempts (`attempt_ms/0`), the 350 ms and 700 ms sleeps and two 8 s
  store-lock waits come to about 122 s (`worst_case_ms/0`, held below the
  threshold by a test). The
  receive wait bounds each socket read; a token response is one small body. It
  stays at Req's 15 s default: a shorter wait would abandon slow successes, and
  an abandoned success loses a rotation. A sign-in's requests under the same
  lock (the code exchange, the account lookup, a region probe) set the same
  bounds.

  **Idle connections.** The bounds' connect options give these requests a
  Finch instance Req starts for them, whose pool would keep an idle connection
  for good. A refresh comes an hour or two after the last one, so it would be
  handed a socket that died meanwhile (the machine slept, a load balancer
  dropped it) and spend an attempt finding out. The pool is therefore stopped
  after 15 s idle, its connections with it (`pool_max_idle_time`).

  `req_options` are merged into each request, except `:retry_sleep`: a test
  seam, a one-argument function that replaces `Process.sleep/1` between
  attempts, so a test of the retries does not wait them out.
  """

  require Logger

  alias FermixCore.Auth.ClientRejection
  alias FermixCore.Auth.JwtClaims
  alias FermixCore.Auth.OAuthProvider
  alias FermixCore.Auth.Redaction
  alias FermixCore.Net.Egress

  @max_attempts 3
  @retry_base_ms 350

  @pool_timeout_ms 5_000
  @connect_timeout_ms 10_000
  @receive_timeout_ms 15_000
  # Finch closes a connection whose answer timed out before it returns the
  # error, and closing TLS waits up to 5 s for the peer to close its side
  # (OTP ssl's `close/1`).
  @tls_close_wait_ms 5_000
  # The shared pools' idle bound (`FermixCore.Application`).
  @pool_max_idle_ms 15_000

  # A 4xx is the OAuth server's verdict on the grant (invalid_grant,
  # refresh_token_reused, …), and retrying the same dead refresh token can
  # never succeed, except 408 and 429: the endpoint did not act on the request
  # (it timed the request out, or is rate-limiting), so those take the bounded
  # retries a 5xx takes.
  defguardp permanent_status(status)
            when status >= 400 and status < 500 and status not in [408, 429]

  # The longest one refresh can take: every attempt at its full timeouts, plus
  # the sleeps between them. Public so a test can hold it under the profile
  # lock's stale threshold.
  @doc false
  @spec worst_case_ms() :: pos_integer()
  def worst_case_ms do
    sleeps_ms = Enum.sum(for attempt <- 1..(@max_attempts - 1), do: @retry_base_ms * attempt)
    @max_attempts * attempt_ms() + sleeps_ms
  end

  # The longest one request under `request_bounds/0` can take: each bound at
  # its full length, then the close of a connection whose answer timed out.
  # Public for the other sections under the profile lock and their tests.
  @doc false
  @spec attempt_ms() :: pos_integer()
  def attempt_ms,
    do: @pool_timeout_ms + @connect_timeout_ms + @receive_timeout_ms + @tls_close_wait_ms

  @type tokens :: %{
          access_token: String.t(),
          refresh_token: String.t() | nil,
          expires_at: DateTime.t() | nil,
          scope: String.t() | nil,
          id_token: String.t() | nil,
          earliest_refresh_at: term()
        }

  @spec refresh(OAuthProvider.t(), String.t(), keyword()) :: {:ok, tokens()} | {:error, term()}
  def refresh(%OAuthProvider{} = provider, refresh_token, req_options)
      when is_binary(refresh_token) and is_list(req_options) do
    {sleep, req_options} = pop_retry_sleep(req_options)
    do_refresh(provider, refresh_token, req_options, sleep, 1)
  end

  # The `:retry_sleep` seam leaves the options before any Req merge. One that
  # is not a one-argument function is refused here, not at the first retry
  # under the profile lock.
  defp pop_retry_sleep(req_options) do
    case Keyword.pop(req_options, :retry_sleep, &Process.sleep/1) do
      {sleep, rest} when is_function(sleep, 1) ->
        {sleep, rest}

      {other, _rest} ->
        raise ArgumentError,
              ":retry_sleep must be a one-argument function, got: #{inspect(other)}"
    end
  end

  defp do_refresh(%OAuthProvider{} = provider, refresh_token, req_options, sleep, attempt) do
    # `extra_refresh_params` sits under the grant's own fields, so a provider
    # definition can add what its endpoint requires (ChatGPT's `resource`) but
    # never rewrite the grant or the client.
    body =
      provider.extra_refresh_params
      |> Map.merge(%{
        "grant_type" => "refresh_token",
        "refresh_token" => refresh_token
      })
      |> Map.merge(OAuthProvider.body_credentials(provider))
      |> URI.encode_query()

    request =
      Req.new(
        [
          url: provider.token_url,
          method: :post,
          body: body,
          headers: OAuthProvider.token_request_headers(provider)
        ] ++ request_bounds()
      )

    response = request |> Req.merge(req_options) |> Egress.attach(:direct) |> Req.request()

    case client_rejection(provider, response) do
      nil -> refresh_response(provider, refresh_token, req_options, sleep, attempt, response)
      rejection -> {:error, rejection}
    end
  end

  # A refused client is refused on every attempt and is no dead grant, so it is
  # recognised before the permanent-4xx clause and before a 200 is read as
  # tokens (GitHub and Slack refuse with a 200). Never retried.
  defp client_rejection(provider, {:ok, %{status: status, body: body}})
       when status == 200 or (status >= 400 and status < 500),
       do: ClientRejection.classify(provider, status, body)

  defp client_rejection(_provider, _response), do: nil

  defp refresh_response(provider, refresh_token, req_options, sleep, attempt, response) do
    case response do
      {:ok, %{status: 200, body: body}} ->
        parse_token_response(body)

      {:ok, %{status: status, body: body}} when permanent_status(status) ->
        {:error, {:permanent, status, body}}

      {:ok, %{status: status}} when attempt < @max_attempts ->
        Logger.warning(
          "RefreshClient: #{provider.id} attempt #{attempt}/#{@max_attempts} got #{status}"
        )

        sleep.(@retry_base_ms * attempt)
        do_refresh(provider, refresh_token, req_options, sleep, attempt + 1)

      {:ok, %{status: status, body: body}} ->
        {:error, "Refresh failed (#{status}): #{Redaction.format(body)}"}

      {:error, reason} when attempt < @max_attempts ->
        Logger.warning(
          "RefreshClient: #{provider.id} attempt #{attempt}/#{@max_attempts} failed: " <>
            Redaction.format(reason)
        )

        sleep.(@retry_base_ms * attempt)
        do_refresh(provider, refresh_token, req_options, sleep, attempt + 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  The bounds every request made under a profile lock sets: pool 5 s, connect
  10 s, receive 15 s, and no Req retry, so each request is one attempt of at
  most 35 s with the close of a timed-out connection (`attempt_ms/0`). Req retries a GET on a transient failure up to three more times
  and honours a `Retry-After` of any length, which no lock's stale threshold
  could bound. A refresh does its own bounded retries. The pool the connect
  options start is stopped after 15 s idle (see "Idle connections").
  """
  @spec request_bounds() :: keyword()
  def request_bounds do
    [
      retry: false,
      pool_timeout: @pool_timeout_ms,
      connect_options: [timeout: @connect_timeout_ms],
      receive_timeout: @receive_timeout_ms,
      pool_max_idle_time: @pool_max_idle_ms
    ]
  end

  defp parse_token_response(%{"access_token" => access} = body) when is_binary(access) do
    expires_at =
      case body["expires_in"] do
        secs when is_integer(secs) and secs > 0 ->
          DateTime.add(DateTime.utc_now(), secs, :second)

        # xAI omits expires_in; derive from the JWT exp claim (§6.4).
        _ ->
          JwtClaims.expires_at(access)
      end

    # `scope`, `id_token` and `earliest_refresh_at` as the provider sent them:
    # only a ChatGPT refresh reads them (`Auth.ChatGPT.Refresh`).
    {:ok,
     %{
       access_token: access,
       refresh_token: body["refresh_token"],
       expires_at: expires_at,
       scope: body["scope"],
       id_token: body["id_token"],
       earliest_refresh_at: body["earliest_refresh_at"]
     }}
  end

  defp parse_token_response(_body), do: {:error, :invalid_token_response}
end
