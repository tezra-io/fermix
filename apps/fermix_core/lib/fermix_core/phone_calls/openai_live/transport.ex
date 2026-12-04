defmodule FermixCore.PhoneCalls.OpenAILive.Transport do
  @moduledoc """
  GPT-Live's phone-call transport: `PhoneCalls.CallTransport` over the
  GPT-Live adapter (`OpenAILive`, `OpenAILive.Sideband`), the transport the
  `telnyx_credential_v1` profile names. OpenAI dials the call out through the
  owner's Telnyx connection, and the call's connection is the sideband
  WebSocket.

  `create_request/1` turns the seam's request into GPT-Live's own: the texts
  the session knows from its start become `developer` messages in `input`,
  where the vendor puts context a session needs from the start, and the
  connection becomes the create's `trunk`. The trunk's address is the
  certified carrier's signalling address
  (`CarrierProfile.signalling_address/0`), never a setting, so OpenAI is only
  ever told to present the connection's password to Telnyx. OpenAI's create
  request takes the trunk as `sips:host[:port]`, so the address is
  `sips:sip.telnyx.com:5061`. The seam's telemetry identifiers have no place
  in GPT-Live's create: the vendor's session calls no model provider through
  Fermix.

  The sideband is handed both of a call's credentials, the API key it
  attaches with and the trunk password, so that no word the vendor says
  during the call reaches the worker holding either (`OpenAILive.scrubber/1`).

  From the wiring `opts` it takes the origins (`:base_url`, `:ws_base_url`),
  the egress (`:egress`, a test's) and the sideband's two step limits
  (`:sideband_connect_ms`, `:sideband_handshake_read_ms`, a test's as well:
  `Sideband.start_link/1` says why), and keeps `refused:` as the seam says
  (`CallTransport.wired/1`).
  """

  @behaviour FermixCore.PhoneCalls.CallTransport

  alias FermixCore.PhoneCalls.CallTransport
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Config
  alias FermixCore.PhoneCalls.OpenAILive
  alias FermixCore.PhoneCalls.OpenAILive.Sideband

  @http_opts [:base_url, :ws_base_url, :egress]
  @ws_opts [:ws_base_url, :egress, :sideband_connect_ms, :sideband_handshake_read_ms]

  @doc "Places the call: one `POST /v1/live/sessions`, never retried."
  @impl CallTransport
  @spec create_session(CallTransport.create_request(), keyword()) :: OpenAILive.create_result()
  def create_session(request, opts) when is_map(request) and is_list(opts) do
    with :ok <- CallTransport.wired(opts),
         do: OpenAILive.create_session(create_request(request), Keyword.take(opts, @http_opts))
  end

  @doc """
  GPT-Live's create request for the seam's `request`. Pure. A value
  `request` lacks stays absent, for `OpenAILive.create_session/2` to refuse
  in its own words.
  """
  @spec create_request(map()) :: OpenAILive.create_request()
  def create_request(request) when is_map(request) do
    %{
      api_key: Map.get(request, :api_key),
      model: Map.get(request, :model),
      instructions: Map.get(request, :instructions),
      input: input(Map.get(request, :context)),
      voice: Map.get(request, :voice),
      destination: Map.get(request, :destination),
      trunk: %{
        provider_url: trunk_address(),
        username: Map.get(request, :sip_username),
        password: Map.get(request, :sip_password),
        caller_number: Map.get(request, :caller_number)
      }
    }
  end

  @doc """
  Attaches the sideband to `session_id` with the call's API key, linked to the
  caller; every word it hands the caller is scrubbed of the key and the trunk
  password.
  """
  @impl CallTransport
  @spec attach(String.t(), CallTransport.credentials(), keyword()) ::
          {:ok, pid()} | {:error, term()}
  def attach(session_id, %{api_key: api_key, sip_password: password}, opts)
      when is_binary(session_id) and is_binary(api_key) and is_binary(password) and
             is_list(opts) do
    case CallTransport.wired(opts) do
      :ok ->
        opts
        |> Keyword.take(@ws_opts)
        |> Keyword.merge(session_id: session_id, api_key: api_key, secrets: [password])
        |> Sideband.start_link()

      {:error, {:not_sent, reason}} ->
        {:error, reason}
    end
  end

  @doc "The bound on a whole attach (the sideband's connect plus its upgrade read)."
  @impl CallTransport
  @spec attach_deadline_ms() :: pos_integer()
  def attach_deadline_ms, do: Sideband.attach_deadline_ms()

  @doc "Presses one keypad key, once."
  @impl CallTransport
  @spec send_dtmf(pid(), String.t()) ::
          CallTransport.send_result() | {:error, :invalid_dtmf_key}
  def send_dtmf(sideband, key) when is_pid(sideband) and is_binary(key),
    do: Sideband.send_dtmf(sideband, key)

  @doc "Spoken context: a delegation's result, or with `nil` something for the whole call."
  @impl CallTransport
  @spec send_commentary(pid(), String.t() | nil, String.t()) :: CallTransport.send_result()
  def send_commentary(sideband, delegation_id, content)
      when is_pid(sideband) and is_binary(content),
      do: Sideband.send_commentary(sideband, delegation_id, content)

  @doc "Closes the sideband socket normally. Not ending the call: that is `hangup/3`."
  @impl CallTransport
  @spec close(pid()) :: :ok
  def close(sideband) when is_pid(sideband), do: Sideband.close(sideband)

  @doc "Stops a sideband that never attached in time; no exit signal follows."
  @impl CallTransport
  @spec stop(pid()) :: :ok
  def stop(sideband) when is_pid(sideband), do: Sideband.stop(sideband)

  @doc "The documented hangup control for `session_id`: one request with the call's API key."
  @impl CallTransport
  @spec hangup(String.t(), CallTransport.credentials(), keyword()) ::
          CallTransport.hangup_result()
  def hangup(session_id, %{api_key: api_key}, opts)
      when is_binary(session_id) and is_binary(api_key) and is_list(opts),
      do: send_hangup(session_id, api_key, opts)

  @doc """
  The Manager's cleanup for a known session no worker owns: one hangup over
  the wiring `opts`, the OpenAI Platform key resolved now (a refused
  transport resolves none). `:ok` when the vendor accepted it or said there
  was nothing to hang up; otherwise the error, in the transport's words. A
  key that does not resolve sends nothing: `{:error, {:not_sent, reason}}`.
  """
  @impl CallTransport
  @spec cleanup_hangup(String.t(), keyword()) :: CallTransport.cleanup_result()
  def cleanup_hangup(session_id, opts)
      when is_binary(session_id) and session_id != "" and is_list(opts) do
    with :ok <- CallTransport.wired(opts),
         {:ok, api_key} <- cleanup_key(),
         {:ok, _accepted_or_ended} <- send_hangup(session_id, api_key, opts) do
      :ok
    end
  end

  @doc """
  Whether a call placed now could be controlled: its sideband, a WebSocket,
  dialed directly (`OpenAILive.control_route/1`, the check the create makes
  before it sends), over `opts`' `:ws_base_url` and `:egress`.
  """
  @impl CallTransport
  @spec route(keyword()) :: :ok | {:error, {:not_sent, :proxy_unsupported_transport}}
  def route(opts) when is_list(opts),
    do: opts |> Keyword.take([:ws_base_url, :egress]) |> OpenAILive.control_route()

  @doc "OpenAI places and carries a GPT-Live call: it runs on no phone helper of Fermix's."
  @impl CallTransport
  @spec phone_helper?(keyword()) :: true
  def phone_helper?(opts) when is_list(opts), do: true

  defp send_hangup(session_id, api_key, opts) do
    with :ok <- CallTransport.wired(opts) do
      opts
      |> Keyword.take([:base_url, :egress])
      |> Keyword.put(:api_key, api_key)
      |> then(&OpenAILive.hangup(session_id, &1))
    end
  end

  # A key that does not resolve sends nothing: the hangup provably never left.
  defp cleanup_key do
    case Config.openai_api_key() do
      {:ok, api_key} -> {:ok, api_key}
      {:error, reason} -> {:error, {:not_sent, reason}}
    end
  end

  # Each text the session knows from its start, as the `developer` message
  # the vendor reads it in.
  defp input(context) when is_list(context), do: Enum.map(context, &developer/1)
  defp input(_absent), do: nil

  defp developer(text) when is_binary(text),
    do: %{
      "type" => "message",
      "role" => "developer",
      "content" => [%{"type" => "input_text", "text" => text}]
    }

  # The certified carrier's signalling address as OpenAI's create request
  # takes a trunk: `sips:host:port`.
  defp trunk_address do
    %{host: host, port: port} = CarrierProfile.signalling_address()
    "sips:#{host}:#{port}"
  end
end
