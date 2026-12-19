defmodule FermixCore.PhoneCalls.OpenAILive do
  @moduledoc """
  The GPT-Live SIP session adapter: the one request that places an outbound
  call, and the hangup control that ends one. The sideband, its events and the
  in-call controls are `OpenAILive.Sideband`, `OpenAILive.Events` and
  `OpenAILive.Controls`.

  The same create starts a voice call's WebRTC connection (M117 Stage 3,
  `Realtime.OpenAILiveRtc`): the request names an `sdp`, the WebRTC helper's
  offer, instead of a `destination` and a `trunk`, the body carries the same
  session with the transport `%{"type" => "webrtc", "sdp" => offer}`, and a
  success also returns the answer, `sdp`. That create asks no sideband route:
  the connection's media is the helper's, whose route its caller checks.

  Every wire shape here is from OpenAI's pages: *Telephony and SIP*, the
  *Create Live session* reference, *Usage and graceful close*, *Server-side
  controls* and the *Sideband WebSocket* reference.

  ## Creating the call

  `create_session/2` sends one `POST /v1/live/sessions` through
  `Net.HttpClient.request_once/3`, which never retries, never follows a
  redirect and says whether the request provably never left. Each SIP create
  places a new call and the vendor documents no idempotency key, so nothing in
  this path ever sends it twice. The body is the session (`model`,
  `instructions`, `input`, `audio.output.voice`, `delegation: client`,
  `store: false`) and the SIP transport (`destination` and the trunk's
  `provider_url`, digest `auth` and `caller_number`). There is no
  `audio.format`: SIP negotiates it.

  Its result is one of four, and they are the only ones:

    * `{:ok, %{session_id: id, http_status: 200 | 201, transport_type: type}}`
      — a documented success status carrying a session id, the id returned
      exactly as sent. The *Telephony and SIP* guide shows `200`, the create
      reference `201`; both are accepted. Success means the session exists and
      a call is being placed, never that anyone answered.
    * `{:error, {:rejected, status, vendor}}` — the answer itself proves the
      provider decided not to place the call: any 4xx (429 included), or a 5xx
      other than 504 that carries the API's own error envelope (a JSON
      `error` object with a `message`), which is the origin saying the request
      failed; the SIP guide's transport-setup failure (502) is one. `vendor` is
      `%{message, code, type}` in the vendor's own words, except that a
      refused key's message, which quotes the key, is replaced by the
      engine's sentence.
    * `{:error, {:not_sent, reason}}` — the request provably never left: an
      argument that fails the documented shape (`{:invalid, field}`, never the
      value), a sideband route the proxy would carry
      (`:proxy_unsupported_transport`, refused before dialing because the call
      could not be controlled), a refused connection, a name that does not
      resolve, or no pooled connection.
    * `{:error, {:unknown, reason}}` — anything else: a timeout, a closed
      connection, a 504 (documented as an initialization timeout), any other
      5xx without the vendor's envelope (`{:http_status, status, vendor}`: an
      empty or unreadable body, or a gateway's page standing in for a lost
      origin answer), a success status without a session id, an unexpected
      status. The call may exist.

  ## Ending the call

  `hangup/2` sends `POST /v1/live/sessions/{id}/hangup` with no body, once.
  The vendor documents `200 OK` with an empty body as success and documents
  nothing about a second hangup or a hangup of an ended session; see
  `hangup/2` for how those are read.

  ## Where requests go

  To the origins the caller names (`:base_url`, `:ws_base_url`), else the
  vendor's, `api_base_url/0` and `Sideband.ws_base_url/0`. Nothing here reads
  the process environment or configuration: which origins a build's calls go
  to is the composition root's decision (`FermixCore.Application`, which
  wires a development build's eval fixture origin and refuses every call in a
  test build), handed down through `OpenAILive.Transport`.

  ## Credentials

  The create body carries the trunk's password and the headers the API key.
  Nothing in this adapter logs, traces or returns a body or a header, and
  nothing downstream does either: the worker keeps the request only inside the
  task that sends it. What does leave is the reason, which becomes a call's
  failure words in the owner's chat, the ledger and telemetry. So every reason
  of every shape is free of both secrets: vendor words and exception messages
  are scrubbed of each secret in every form it can take inside a message
  (`PhoneCalls.SecretScrub`), a refused key's message (which quotes the key,
  masked) is withheld, and a key no request could carry is refused before it
  is sent (`CallTransport.sendable_api_key?/1`). The same scrub, as a function
  (`scrubber/1`), is what `OpenAILive.Sideband` passes every message it hands
  the worker through, so what the vendor says during a call is free of both
  secrets too.
  """

  alias FermixCore.Net.Egress
  alias FermixCore.Net.HttpClient
  alias FermixCore.PhoneCalls.CallTransport
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Limits
  alias FermixCore.PhoneCalls.OpenAILive.Sideband
  alias FermixCore.PhoneCalls.SecretScrub
  alias FermixCore.PhoneCalls.UsNumbers

  @api_base_url "https://api.openai.com"
  @sessions_path "/v1/live/sessions"
  @vendor_text_limit 1_000
  @redacted SecretScrub.redacted()
  # The vendor's `error.code` and `error.type` are fixed identifiers.
  @identifier ~r/\A[a-z0-9_.]{1,64}\z/
  # The field an error names, such as `session.input[2]`.
  @param ~r/\A[a-z0-9_.\[\]]{1,128}\z/
  # OpenAI quotes a refused key back masked, with its first and last
  # characters: `sk-proj-ab****…****wxyz`.
  @masked_key ~r/sk-[A-Za-z0-9_\-]*\*{3,}[A-Za-z0-9_\-]*/

  # `sips:host[:port][;transport=tcp]`: no userinfo, path, headers or other
  # parameters (create reference).
  @provider_url ~r/\Asips:[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?(?::\d{1,5})?(?:;transport=tcp)?\z/
  @max_input_items 128
  @max_session_id_bytes 512
  # A WebRTC offer, as the helper bounds it (`priv/webrtc_helper/PROTOCOL.md`).
  @max_sdp_bytes 65_536

  @type trunk :: %{
          provider_url: String.t(),
          username: String.t(),
          password: String.t(),
          caller_number: String.t()
        }

  @typedoc "A create that places a phone call over the trunk."
  @type sip_request :: %{
          api_key: String.t(),
          model: String.t(),
          instructions: String.t(),
          input: [map()],
          voice: String.t(),
          destination: String.t(),
          trunk: trunk()
        }

  @typedoc "A create that starts a voice call's WebRTC connection from the helper's offer."
  @type webrtc_request :: %{
          api_key: String.t(),
          model: String.t(),
          instructions: String.t(),
          input: [map()],
          voice: String.t(),
          sdp: String.t()
        }

  @type create_request :: sip_request() | webrtc_request()

  @type vendor :: CallTransport.vendor()

  @typedoc "A created session; `sdp` is the answer, present when the vendor sent one."
  @type created :: %{
          required(:session_id) => String.t(),
          required(:http_status) => 200 | 201,
          required(:transport_type) => String.t() | nil,
          optional(:sdp) => String.t()
        }

  @type create_result ::
          {:ok, created()}
          | {:error, {:rejected, pos_integer(), vendor()}}
          | {:error, {:not_sent, term()}}
          | {:error, {:unknown, term()}}

  @type hangup_result :: CallTransport.hangup_result()

  @doc "The production API origin."
  @spec api_base_url() :: String.t()
  def api_base_url, do: @api_base_url

  @doc """
  Creates one Live session: places an outbound call (the SIP transport), or
  starts a voice call's WebRTC connection (a request naming an `sdp`).

  `request` is every input, explicit (see `t:create_request/0`); nothing is
  read from configuration. `opts`:

    * `:base_url` — the API origin, default `api_base_url/0`.
    * `:ws_base_url` — the sideband origin, default `Sideband.ws_base_url/0`,
      checked against the egress route before anything is sent.
    * `:egress` — default `Egress.active/0`.

  See the module doc for the four results. There is no retry anywhere in this
  path, and no result here means the call was answered.
  """
  @spec create_session(create_request(), keyword()) :: create_result()
  def create_session(%{} = request, opts) when is_list(opts) do
    egress = egress(opts)
    origins = origins(opts)

    with :ok <- validate_request(request),
         :ok <- transport_route(request, origins.ws, egress) do
      request
      |> create_req(origins.http)
      |> HttpClient.request_once(create_label(request), egress)
      |> classify_create(secrets(request))
    end
  end

  @doc """
  The create body for `request`, as JSON-ready maps. Pure. A SIP body carries
  the trunk password, so it goes nowhere but the wire.
  """
  @spec create_body(create_request()) :: map()
  def create_body(request) do
    session = %{
      "model" => request.model,
      "instructions" => request.instructions,
      "audio" => %{"output" => %{"voice" => request.voice}},
      "delegation" => %{"type" => "client"},
      "store" => false
    }

    %{"session" => put_input(session, request.input), "transport" => transport_body(request)}
  end

  defp transport_body(%{trunk: %{} = trunk} = request) do
    %{
      "type" => "sip",
      "destination" => request.destination,
      "trunk" => %{
        "provider_url" => trunk.provider_url,
        "auth" => %{
          "type" => "digest",
          "username" => trunk.username,
          "password" => trunk.password
        },
        "caller_number" => trunk.caller_number
      }
    }
  end

  defp transport_body(%{sdp: sdp}), do: %{"type" => "webrtc", "sdp" => sdp}

  @doc """
  Reads one `request_once/3` result for a create. Pure; `secrets` are scrubbed
  from any vendor text kept. Public so every branch has a fixture.
  """
  @spec classify_create(
          {:ok, Req.Response.t()} | {:error, {:not_sent | :unknown, Exception.t()}},
          [String.t()]
        ) :: create_result()
  def classify_create({:ok, %Req.Response{status: status} = response}, secrets)
      when status in [200, 201] and is_list(secrets) do
    case decode(response.body) do
      {:ok, %{"session" => %{"id" => id}} = body} when is_binary(id) and id != "" ->
        created = %{session_id: id, http_status: status, transport_type: transport_type(body)}
        {:ok, put_answer(created, body)}

      _no_id ->
        {:error, {:unknown, {:success_without_session_id, status}}}
    end
  end

  def classify_create({:ok, %Req.Response{status: status} = response}, secrets)
      when status in 400..499 and is_list(secrets),
      do: {:error, {:rejected, status, vendor(response, secrets)}}

  def classify_create({:ok, %Req.Response{status: status} = response}, secrets)
      when status in 500..599 and is_list(secrets),
      do: server_error(response, secrets)

  def classify_create({:ok, %Req.Response{status: status}}, secrets) when is_list(secrets),
    do: {:error, {:unknown, {:unexpected_status, status}}}

  def classify_create({:error, {kind, error}}, secrets)
      when kind in [:not_sent, :unknown] and is_list(secrets),
      do: {:error, {kind, transport_reason(error, secrets)}}

  @doc """
  Ends the call through the documented hangup control: one
  `POST /v1/live/sessions/{session_id}/hangup` with no body, never retried.

  `opts`: `:api_key` (required), `:base_url` (default `api_base_url/0`),
  `:egress` (default `Egress.active/0`).

    * `{:ok, :accepted}` — a 2xx; the vendor documents `200` with an empty body.
    * `{:ok, {:already_ended, status, vendor}}` — a 404, 409 or 410 in the
      API's own error envelope: the origin says there is nothing to hang up.
      Not a documented contract: OpenAI documents neither a second hangup nor
      a hangup of an ended session, so this reading is an assumption for the
      live proof, and it is not evidence that the call ended. The same
      statuses without the envelope (an edge's page) are a refusal to act,
      not an ended session.
    * `{:error, {:rejected, status, vendor}}` — any other 4xx, or a 5xx but 504
      in the vendor's envelope: the hangup was not performed.
    * `{:error, {:not_sent, reason}}` / `{:error, {:unknown, reason}}` — as for
      create: a 504, or a 5xx without the envelope, is unknown.
  """
  @spec hangup(String.t(), keyword()) :: hangup_result()
  def hangup(session_id, opts) when is_binary(session_id) and is_list(opts) do
    api_key = Keyword.fetch!(opts, :api_key)

    with :ok <- check(valid_session_id?(session_id), :session_id),
         :ok <- check(CallTransport.sendable_api_key?(api_key), :api_key) do
      origins(opts).http
      |> hangup_req(session_id, api_key)
      |> HttpClient.request_once("openai_live_sip_hangup", egress(opts))
      |> classify_hangup([api_key])
    end
  end

  @doc "Reads one `request_once/3` result for a hangup. Pure; see `hangup/2`."
  @spec classify_hangup(
          {:ok, Req.Response.t()} | {:error, {:not_sent | :unknown, Exception.t()}},
          [String.t()]
        ) :: hangup_result()
  def classify_hangup({:ok, %Req.Response{status: status}}, secrets)
      when status in 200..299 and is_list(secrets),
      do: {:ok, :accepted}

  def classify_hangup({:ok, %Req.Response{status: status} = response}, secrets)
      when status in [404, 409, 410] and is_list(secrets) do
    case read_answer(response, secrets) do
      {:envelope, vendor} -> {:ok, {:already_ended, status, vendor}}
      {:other, vendor} -> {:error, {:rejected, status, vendor}}
    end
  end

  def classify_hangup({:ok, %Req.Response{status: status} = response}, secrets)
      when status in 400..499 and is_list(secrets),
      do: {:error, {:rejected, status, vendor(response, secrets)}}

  def classify_hangup({:ok, %Req.Response{status: status} = response}, secrets)
      when status in 500..599 and is_list(secrets),
      do: server_error(response, secrets)

  def classify_hangup({:ok, %Req.Response{status: status}}, secrets) when is_list(secrets),
    do: {:error, {:unknown, {:unexpected_status, status}}}

  def classify_hangup({:error, {kind, error}}, secrets)
      when kind in [:not_sent, :unknown] and is_list(secrets),
      do: {:error, {kind, transport_reason(error, secrets)}}

  defp put_input(session, []), do: session
  defp put_input(session, input), do: Map.put(session, "input", input)

  defp create_req(request, base_url) do
    Req.new(
      method: :post,
      url: String.trim_trailing(base_url, "/") <> @sessions_path,
      headers: [{"authorization", "Bearer " <> request.api_key}],
      json: create_body(request),
      decode_body: false,
      receive_timeout: Limits.create_response_wait_ms()
    )
  end

  defp hangup_req(base_url, session_id, api_key) do
    encoded = URI.encode(session_id, &URI.char_unreserved?/1)

    Req.new(
      method: :post,
      url: String.trim_trailing(base_url, "/") <> "#{@sessions_path}/#{encoded}/hangup",
      headers: [{"authorization", "Bearer " <> api_key}],
      body: "",
      decode_body: false,
      receive_timeout: Limits.hangup_response_wait_ms()
    )
  end

  @doc """
  Whether a call placed now could be controlled: `:ok` when its sideband
  origin is dialed directly, `{:error, {:not_sent, :proxy_unsupported_transport}}`
  when the network proxy would carry it. The very test `create_session/2`
  makes before it sends, over the same origins and egress (`opts` as there),
  so `PhoneCalls.Readiness` can tell the owner before a call is asked for.
  """
  @spec control_route(keyword()) :: :ok | {:error, {:not_sent, :proxy_unsupported_transport}}
  def control_route(opts \\ []) when is_list(opts),
    do: sideband_route(origins(opts).ws, egress(opts))

  # A phone call is controlled over the sideband; a WebRTC connection's events
  # ride its own data channel, so it has no sideband to route.
  defp transport_route(%{trunk: _trunk}, ws_base_url, egress),
    do: sideband_route(ws_base_url, egress)

  defp transport_route(%{sdp: _sdp}, _ws_base_url, _egress), do: :ok

  defp create_label(%{trunk: _trunk}), do: "openai_live_sip_create"
  defp create_label(%{sdp: _sdp}), do: "openai_live_webrtc_create"

  # The sideband cannot tunnel through a proxy. A call it could not attach to
  # could not be controlled, so the create is refused before it is sent.
  defp sideband_route(ws_base_url, egress) do
    case Egress.ensure_direct(ws_base_url, egress) do
      :ok ->
        :ok

      {:error, :proxy_unsupported_transport} ->
        {:error, {:not_sent, :proxy_unsupported_transport}}
    end
  end

  defp validate_request(request) do
    with :ok <- check(CallTransport.sendable_api_key?(request[:api_key]), :api_key),
         :ok <- check(present?(request[:model]), :model),
         :ok <- check(present?(request[:instructions]), :instructions),
         :ok <- check(valid_input?(request[:input]), :input),
         :ok <- check(present?(request[:voice]), :voice) do
      validate_transport(request)
    end
  end

  # The transport the request names: an offer's `sdp`, else the SIP fields.
  defp validate_transport(%{sdp: sdp}), do: check(sdp?(sdp), :sdp)

  defp validate_transport(request) do
    with :ok <- check(UsNumbers.e164?(request[:destination]), :destination),
         do: validate_trunk(Map.get(request, :trunk))
  end

  defp sdp?(sdp),
    do: is_binary(sdp) and byte_size(sdp) in 1..@max_sdp_bytes and String.valid?(sdp)

  defp validate_trunk(%{} = trunk) do
    with :ok <- check(provider_url?(trunk[:provider_url]), :provider_url),
         :ok <- check(credential?(:username, trunk[:username]), :username),
         :ok <- check(credential?(:password, trunk[:password]), :password) do
      check(UsNumbers.e164?(trunk[:caller_number]), :caller_number)
    end
  end

  defp validate_trunk(_trunk), do: {:error, {:not_sent, {:invalid, :trunk}}}

  # The connection's one credential rule, which the settings keep too.
  defp credential?(kind, value), do: CarrierProfile.check_credential(kind, value) == :ok

  defp check(true, _field), do: :ok
  defp check(false, field), do: {:error, {:not_sent, {:invalid, field}}}

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp valid_input?(input),
    do: is_list(input) and length(input) <= @max_input_items and Enum.all?(input, &is_map/1)

  defp provider_url?(value), do: is_binary(value) and Regex.match?(@provider_url, value)

  defp valid_session_id?(id), do: id != "" and byte_size(id) <= @max_session_id_bytes

  defp secrets(%{api_key: api_key, trunk: %{password: password}}), do: [api_key, password]
  defp secrets(%{api_key: api_key, sdp: _sdp}), do: [api_key]

  # What the caller named, else the vendor's.
  defp origins(opts) do
    %{
      http: Keyword.get(opts, :base_url, @api_base_url),
      ws: Keyword.get(opts, :ws_base_url, Sideband.ws_base_url())
    }
  end

  defp egress(opts), do: Keyword.get_lazy(opts, :egress, &Egress.active/0)

  defp transport_type(%{"transport" => %{"type" => type}}) when is_binary(type), do: type
  defp transport_type(_body), do: nil

  # A WebRTC create's answer to the offer; a SIP create has none.
  defp put_answer(created, %{"transport" => %{"sdp" => sdp}}) when is_binary(sdp) and sdp != "",
    do: Map.put(created, :sdp, sdp)

  defp put_answer(created, _body), do: created

  defp decode(body) when is_binary(body) and body != "", do: Jason.decode(body)
  defp decode(_body), do: {:error, :empty}

  # A 5xx is the origin's refusal only when it says so in its own error
  # envelope. A gateway's page, an empty or unreadable body, or the documented
  # initialization timeout (504, with or without the envelope) can stand for an
  # answer lost after the call was placed, so they are unknown.
  defp server_error(%Req.Response{status: status} = response, secrets) do
    case {status, read_answer(response, secrets)} do
      {504, {_kind, vendor}} -> {:error, {:unknown, {:http_status, 504, vendor}}}
      {_status, {:envelope, vendor}} -> {:error, {:rejected, status, vendor}}
      {_status, {:other, vendor}} -> {:error, {:unknown, {:http_status, status, vendor}}}
    end
  end

  defp vendor(response, secrets), do: response |> read_answer(secrets) |> elem(1)

  # `{:envelope, vendor}` when the body is the API's own error envelope (a JSON
  # object whose `error` is an object with a `message`), `{:other, vendor}` for
  # any other body, kept as its words. `code` and `type` are kept only when
  # they read as the fixed identifiers they are.
  defp read_answer(%Req.Response{status: status, body: body}, secrets) do
    case decode(body) do
      {:ok, %{"error" => %{"message" => message} = error}} when is_binary(message) ->
        code = identifier(error["code"])

        vendor = %{
          message: words(status, code, message, secrets),
          code: code,
          type: identifier(error["type"])
        }

        {:envelope, put_param(vendor, error["param"])}

      _not_an_envelope ->
        {:other, %{message: words(status, nil, body, secrets), code: nil, type: nil}}
    end
  end

  defp words(401, code, _text, _secrets), do: refused_key(code)

  defp words(_status, code, text, secrets) do
    case key_refusal(code, text) do
      {:withhold, sentence} -> sentence
      :keep -> vendor_text(text, secrets)
    end
  end

  @doc """
  The one rule for a vendor message that refuses the API key or names it:
  `{:withhold, sentence}` when its code is `invalid_api_key` or its words
  hold a key, even masked (OpenAI quotes a refused key back with its last
  characters, which no exact-match scrub can see), and the engine's own
  sentence stands in, as `Realtime.SessionServer` does for the same refusal;
  `:keep` for any other. A create's or hangup's 401 is that refusal too. The
  sideband applies it to every error and failure event.
  """
  @spec key_refusal(term(), term()) :: {:withhold, String.t()} | :keep
  def key_refusal(code, message) do
    if code == "invalid_api_key" or (is_binary(message) and Regex.match?(@masked_key, message)),
      do: {:withhold, refused_key(identifier(code))},
      else: :keep
  end

  defp refused_key(nil), do: "OpenAI did not accept the API key."
  defp refused_key(code), do: "OpenAI did not accept the API key (#{code})."

  defp identifier(value) when is_binary(value) do
    if Regex.match?(@identifier, value), do: value, else: nil
  end

  defp identifier(_value), do: nil

  # The field the vendor named, only when it named one: a voice call's
  # WebRTC create starts again without the chat when it is the input (M56 §8).
  defp put_param(vendor, param) when is_binary(param) do
    if Regex.match?(@param, param), do: Map.put(vendor, :param, param), else: vendor
  end

  defp put_param(vendor, _param), do: vendor

  defp vendor_text(text, secrets) when is_binary(text) and text != "" do
    text
    |> scrub(secrets)
    |> String.slice(0, @vendor_text_limit)
  end

  defp vendor_text(_text, _secrets), do: nil

  # Every reason is built here, so this is where secrets leave it: an
  # exception's message (the HTTP/1 client quotes a header value it refuses)
  # and a transport reason whose printed form holds one.
  defp transport_reason(%Req.TransportError{reason: reason}, secrets),
    do: {:transport, scrub_term(reason, secrets)}

  defp transport_reason(error, secrets) when is_exception(error) do
    if HttpClient.connection_unavailable?(error),
      do: :connection_unavailable,
      else: {:exception, error.__struct__, vendor_text(Exception.message(error), secrets)}
  end

  # The term as it is, unless its printed form holds a secret: then that
  # printed form, scrubbed and bounded.
  defp scrub_term(term, secrets) do
    printed = inspect(term, limit: :infinity, printable_limit: :infinity)
    scrubbed = scrub(printed, secrets)

    if scrubbed == printed, do: term, else: String.slice(scrubbed, 0, @vendor_text_limit)
  end

  defp scrub(text, secrets), do: openai_text(text, SecretScrub.forms(secrets))

  # The shared scrub's forms, then OpenAI's own rule: a key it quotes back
  # masked, which no exact-match form can see.
  defp openai_text(text, forms),
    do: text |> SecretScrub.text(forms) |> then(&Regex.replace(@masked_key, &1, @redacted))

  @doc """
  The scrub every vendor word leaves this adapter through, as a function of
  the call's `secrets` (its API key and trunk password): the shared scrub
  (`PhoneCalls.SecretScrub`: every string of its term, map keys included,
  scrubbed of each secret in every form it can take inside a message, the
  term's structure kept), with OpenAI's own rule added, so a key OpenAI
  quotes back masked is scrubbed whole too. The function closes over the
  secrets, so whoever holds it (the sideband, for the life of a call) holds
  no credential it could print.
  """
  @spec scrubber([String.t()]) :: (term() -> term())
  def scrubber(secrets) when is_list(secrets) do
    forms = SecretScrub.forms(secrets)
    fn term -> SecretScrub.term(term, &openai_text(&1, forms)) end
  end
end
