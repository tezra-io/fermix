defmodule FermixCore.Net.HttpClient do
  @moduledoc """
  Outbound HTTP wrapper with single-retry on stale-pool transport errors.

  Long-running daemons keep Finch HTTPS connection pools open to a small set
  of API hosts (OpenAI, ChatGPT, Telegram, Discord, Slack, WhatsApp). After
  the host machine sleeps or sits idle for hours, cloud LBs RST those
  connections without notifying the client. The first request after wake
  pulls a "live" pooled connection, hits the dead socket, and surfaces as
  `Req.TransportError{reason: :closed}` (or `:econnrefused` against some
  edges). A single retry opens a fresh connection and recovers transparently.

  Every request runs on a shared pool started in `FermixCore.Application`:
  `FermixCore.Finch`, or its proxied twin when `FermixCore.Net.Egress` routes
  the destination through the configured proxy. The pool is chosen at the
  adapter, once per hop, so a redirect is routed for the host it lands on. Both
  pools' `conn_max_idle_time` discards connections
  that sat idle too long at checkout — so the stale-socket class mostly
  self-heals before a request can hit it, and the retry below is guaranteed
  a freshly handshaked connection rather than a second dead socket from the
  same pool. Req forbids combining `:finch` with `:connect_options`, so
  callers must not pass `connect_options`; per-host connection options
  belong in the pool definition (see `FermixCore.Application`).

  A failure of the proxy itself comes back as
  `%Req.TransportError{reason: {:proxy, reason}}` and is not retried here: it
  is not a stale socket, and nothing falls back to a direct dial.

  This wrapper deliberately does NOT retry `:timeout` — a slow server should
  not be hammered. It also does NOT retry HTTP-level errors (4xx/5xx); use
  Req's own `:retry` option for those.

  Mid-stream `:closed` after some chunks have been consumed is also retried
  blindly here. That can occasionally cost a duplicate request when a real
  network blip hits mid-response. We accept the trade in exchange for
  recovering every wake-from-sleep failure transparently — the duplicate
  case is rare and the alternative is requiring per-caller bookkeeping for
  a single shared concern.

  A request that must never be sent twice (a phone call's creation) uses
  `request_once/3` instead: the same pool and route, no retry of any kind, and
  a result that says whether the request provably never left or might have.
  A request built where its options arrive as one keyword list (a provider
  adapter's `req_options`) is sent once by `request/3` too when those options
  were merged with `merge/2` and say `stale_retry: false`: one call, one
  request, and the same result shape as any other.

  Finch does NOT return an error tuple when a connection-pool checkout exceeds
  its queue timeout: it `reraise`s a `RuntimeError` ("Finch was unable to
  provide a connection within the timeout due to excess queuing for
  connections") in the caller. Unwrapped, that raise crashes the caller — a
  starved `api.telegram.org` pool once aborted an entire agent turn through the
  cosmetic typing indicator, surfacing only as the generic "I encountered an
  error" reply. `run/2` catches that raise and returns it as the
  `{:error, Exception.t()}` this function already promises, so a transient pool
  exhaustion fails the one request instead of the calling process. Programming
  errors (ArgumentError, FunctionClauseError, …) are not `RuntimeError`s and
  still crash loud.
  """

  require Logger

  alias FermixCore.Net.Egress

  @retry_reasons [:closed, :econnrefused]

  # Transport reasons only a connect can produce, so the request was never
  # written (`request_once/3`). `:ehostunreach` and the like are not here: a
  # connection that is already up can report them after the request went out.
  @never_sent_reasons [:econnrefused, :nxdomain]

  # Substring of the RuntimeError Finch reraises on a pool-checkout queue
  # timeout ("Finch was unable to provide a connection within the timeout due
  # to excess queuing for connections").
  @connection_unavailable_marker "unable to provide a connection"

  # This client's own options, kept on the request by `merge/2`.
  @client_options [:stale_retry]
  @private_key :fermix_http_client

  @doc """
  Merges `options` into `req` as `Req.merge/2` does, keeping this client's own
  apart on the request: `stale_retry: false` turns off the stale-socket
  resend `request/3` makes, for a request that must be sent once. Without it
  the resend stays on, as it is for every request built with `Req.merge/2`.
  """
  @spec merge(Req.Request.t(), keyword()) :: Req.Request.t()
  def merge(%Req.Request{} = req, options) when is_list(options) do
    {client, options} = Keyword.split(options, @client_options)

    unless Enum.all?(client, fn {:stale_retry, value} -> is_boolean(value) end) do
      raise ArgumentError, "stale_retry must be a boolean, got: #{inspect(client)}"
    end

    req |> Req.merge(options) |> Req.Request.put_private(@private_key, Map.new(client))
  end

  @spec request(Req.Request.t(), String.t(), Egress.t()) ::
          {:ok, Req.Response.t()} | {:error, Exception.t()}
  def request(%Req.Request{} = req, label, %Egress{} = egress \\ Egress.active())
      when is_binary(label) do
    stale_retry? =
      req |> Req.Request.get_private(@private_key, %{}) |> Map.get(:stale_retry, true)

    req = Egress.attach(req, :pooled, egress)

    case run(req, label) do
      {:error, %Req.TransportError{reason: reason}}
      when stale_retry? and reason in @retry_reasons ->
        Logger.warning("#{label} transport #{reason} — retrying once with a fresh connection")
        run(req, label)

      result ->
        result
    end
  end

  @doc """
  Sends `req` at most once, on the same shared pool and egress route as
  `request/3`, and says what is known about whether it left.

  For a request that must never be repeated, such as one that places a phone
  call: the stale-socket retry above, Req's own `:retry` and Req's redirect
  following (a 307 re-sends the same POST) are all turned off, whatever `req`
  asked for. Nothing in this operation sends a second request.

    * `{:ok, response}`: a response arrived, any status, passed through.
    * `{:error, {:not_sent, exception}}`: the request provably never left this
      machine. Only failures that happen before any byte of it can be written:
      a refused connection, a name that does not resolve, or no pooled
      connection within the checkout timeout.
    * `{:error, {:unknown, exception}}`: everything else. A timeout, a closed
      connection, a TLS alert (the same reason also arrives after the request
      was written) or a malformed response: the server may have read and acted
      on the request. Never treat it as a definite failure.
  """
  @spec request_once(Req.Request.t(), String.t(), Egress.t()) ::
          {:ok, Req.Response.t()}
          | {:error, {:not_sent | :unknown, Exception.t()}}
  def request_once(%Req.Request{} = req, label, %Egress{} = egress \\ Egress.active())
      when is_binary(label) do
    req
    |> Req.merge(retry: false, redirect: false)
    |> Egress.attach(:pooled, egress)
    |> run(label)
    |> classify_once()
  end

  defp classify_once({:ok, %Req.Response{}} = response), do: response

  defp classify_once({:error, %Req.TransportError{reason: reason} = error})
       when reason in @never_sent_reasons,
       do: {:error, {:not_sent, error}}

  defp classify_once({:error, %RuntimeError{} = error}) do
    if connection_unavailable?(error),
      do: {:error, {:not_sent, error}},
      else: {:error, {:unknown, error}}
  end

  defp classify_once({:error, error}), do: {:error, {:unknown, error}}

  # A Finch pool-checkout queue timeout reraises a RuntimeError rather than
  # returning {:error, _}. Convert it to the contract's error tuple so callers
  # treat pool exhaustion as an ordinary, non-fatal error. Pool exhaustion is
  # deliberately not retried here (the outer retry only matches transport
  # tuples) — re-queuing against an over-capacity pool would just hammer it.
  defp run(req, label) do
    Req.request(req)
  rescue
    exception in [RuntimeError] ->
      Logger.warning("#{label} HTTP request failed: #{Exception.message(exception)}")
      {:error, exception}
  end

  @doc """
  True when `exception` is the Finch pool-checkout queue timeout returned by
  `request/2` — the daemon could not obtain *any* connection before the
  checkout timed out.

  It fires whenever the pool cannot hand over a connection in time:
  contention after a burst of concurrent requests, or the wake-from-sleep case
  where the network is not ready yet and connects stall. Callers (e.g. the Codex adapter) use it to mint a typed
  `:connection_unavailable` transport error so transient-infrastructure
  recovery can key on the contract instead of a message string. Every other
  `RuntimeError` is a genuine bug and returns `false`.
  """
  @spec connection_unavailable?(Exception.t() | term()) :: boolean()
  def connection_unavailable?(%RuntimeError{message: message}) when is_binary(message) do
    String.contains?(message, @connection_unavailable_marker)
  end

  def connection_unavailable?(_other), do: false
end
