defmodule FermixCore.PhoneCalls.Grok.Transport do
  @moduledoc """
  Grok's phone-call transport: `PhoneCalls.CallTransport` over a bridge of
  Fermix's own (`Grok.Session`), the transport the
  `telnyx_credential_grok_v1` profile names. xAI cannot dial, so Fermix is
  the telephone: the bridge opens the voice's socket
  (`Realtime.XAIRealtimeClient`), then has the phone helper
  (`PhoneCalls.PhoneLeg`) place the call over the owner's Telnyx connection
  at the certified carrier's signalling address
  (`CarrierProfile.signalling_address/0`), and carries the call's audio and
  events between the two. The call's connection is the bridge itself.

  `create_session/2` refuses before anything starts a request no call could
  carry (`{:not_sent, {:invalid, field}}`: a key no header can carry, a
  number that is not E.164, an empty instruction, model or voice, any
  context, which a Grok call has no item to carry in since its brief rides
  in the instructions (`Grok.Voice`), a connection credential outside its
  one rule) and a route the network proxy would carry (`route/1`); then it
  starts a bridge under the Grok subtree (`children/1`) and asks it to place
  the call, waiting at most `Limits.max_place_wait_ms/0`. The bridge finds
  the session id it answers with in its registry: `attach/3`, `hangup/3` and
  `cleanup_hangup/2` find the bridge by it.

  A bridge that is gone has ended its call with its own process: its leg's
  port closes as it ends, the end of the helper's stdin is the helper's
  hang-up, and a helper killed with it leaves a call with no audio, which
  the carrier ends. So a call cannot outlive the process that carries its
  audio by more than the carrier's own no-audio timeout, and `hangup/3`
  answers that there was nothing to end, `cleanup_hangup/2` `:ok`. That is
  this engine's alone: a GPT-Live call is held by OpenAI, whose session
  outlives Fermix, so its hangup must reach the vendor.

  An answer from a bridge comes with no HTTP status (`nil` in
  `t:CallTransport.create_result/0`), unless the voice's socket was refused
  at its upgrade.

  ## Wiring

  From the wiring `opts` it takes, beside `refused:` (`CallTransport.wired/1`):

    * `:grok_refused` — every call is refused with this reason, as
      `refused:` refuses every transport's: a build whose Grok stand-in is
      not there (the composition root's development build on the eval
      fixture, its checkout holding no simulated phone helper) never sends a
      Grok call to the vendor.
    * `:xai_ws_base_url` — the voice socket's origin, default the vendor's
      (`XAIRealtimeClient.ws_base_url/0`); `:egress`, a test's; and the
      socket's two step limits, `:xai_connect_ms` and `:xai_handshake_read_ms`
      (a test's, its arrival bound: `XAIRealtimeClient.start_link/1`).
    * `:carrier_address` (default `CarrierProfile.signalling_address/0`),
      `:carrier_roots_pem` (the roots a stand-in carrier is verified
      against, none by default) and `:stun_address` (default
      `stun_address/0`; `nil` asks none).
    * `:sip_helper_path` — the helper, default `PhoneLeg.default_binary_path/0`.
    * `:grok_names` — the Grok subtree's names (`Grok.Supervisor`), for a
      test that runs several.
    * `:grok_session` — the bridge's seams, a test's (`Grok.Session`'s
      `:client`, `:leg`, `:sleep_guard`, `:schedule`, `:monotonic`).
  """

  @behaviour FermixCore.PhoneCalls.CallTransport

  alias FermixCore.Net.Egress
  alias FermixCore.PhoneCalls.Call.Keypad
  alias FermixCore.PhoneCalls.CallTransport
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Grok
  alias FermixCore.PhoneCalls.Grok.Session
  alias FermixCore.PhoneCalls.Limits
  alias FermixCore.PhoneCalls.PhoneLeg
  alias FermixCore.PhoneCalls.UsNumbers
  alias FermixCore.Realtime.XAIRealtimeClient

  # Telnyx's address-discovery server, which the helper asks for this
  # computer's public address before it places the call.
  @stun %{host: "stun.telnyx.com", port: 3478}

  @default_names %{
    supervisor: Grok.Supervisor,
    registry: Grok.Registry,
    sessions: Grok.Sessions
  }

  @session_seams [:client, :leg, :sleep_guard, :schedule, :monotonic]
  @nothing_to_end %{message: nil, code: nil, type: nil}

  @doc "Telnyx's STUN server, which the helper is told to ask."
  @spec stun_address() :: %{host: String.t(), port: pos_integer()}
  def stun_address, do: @stun

  @doc "The Grok subtree (`Grok.Supervisor`), under the wiring's names."
  @impl CallTransport
  @spec children(keyword()) :: [Supervisor.child_spec()]
  def children(opts) when is_list(opts), do: [Grok.Supervisor.child_spec(names(opts))]

  @doc """
  Whether a call placed now could run: `:ok` when every place it dials (the
  voice's socket, the carrier's signalling address and the STUN server) is
  dialed directly, `{:error, {:not_sent, :proxy_unsupported_transport}}`
  when the network proxy would carry one, which none of them can go
  through. The very check `create_session/2` makes before it starts
  anything, over the same wiring (`opts`), for readiness to make first.
  """
  @impl CallTransport
  @spec route(keyword()) :: :ok | {:error, {:not_sent, :proxy_unsupported_transport}}
  def route(opts) when is_list(opts) do
    egress = Keyword.get_lazy(opts, :egress, &Egress.active/0)

    if Enum.all?(destinations(opts), &(Egress.ensure_direct(&1, egress) == :ok)),
      do: :ok,
      else: {:error, {:not_sent, :proxy_unsupported_transport}}
  end

  @doc """
  Whether the phone helper a call's bridge starts is in this install (the
  wiring's `:sip_helper_path`, default the release's), as the leg's own start
  plans it (`PhoneLeg.available?/1`), for readiness to find before any call.
  """
  @impl CallTransport
  @spec phone_helper?(keyword()) :: boolean()
  def phone_helper?(opts) when is_list(opts),
    do: PhoneLeg.available?(binary_path: helper_path(opts))

  @doc "Places the call: one bridge, one dial, never retried."
  @impl CallTransport
  @spec create_session(CallTransport.create_request(), keyword()) ::
          CallTransport.create_result()
  def create_session(request, opts) when is_map(request) and is_list(opts) do
    with :ok <- wired(opts),
         :ok <- check_request(request),
         :ok <- route(opts),
         {:ok, session} <- start_session(request, opts) do
      place(session)
    end
  end

  @doc """
  Attaches to the bridge of `session_id`, linking it to the caller; the
  credentials are the bridge's already. `{:error, :session_ended}` for one
  that is gone.
  """
  @impl CallTransport
  @spec attach(String.t(), CallTransport.credentials(), keyword()) ::
          {:ok, pid()} | {:error, term()}
  def attach(session_id, %{api_key: _key, sip_password: _password}, opts)
      when is_binary(session_id) and is_list(opts) do
    with {:wired, :ok} <- {:wired, wired(opts)},
         {:ok, session} <- find(session_id, opts) do
      true = Process.link(session)
      :ok = Session.attach(session, self())
      {:ok, session}
    else
      {:wired, {:error, {:not_sent, reason}}} -> {:error, reason}
      :none -> {:error, :session_ended}
    end
  end

  @doc "The bound on a whole attach, which the worker times."
  @impl CallTransport
  @spec attach_deadline_ms() :: pos_integer()
  def attach_deadline_ms, do: Limits.bridge_attach_ms()

  @doc "Presses one keypad key, once: the phone sends it as a telephone event."
  @impl CallTransport
  @spec send_dtmf(pid(), String.t()) ::
          CallTransport.send_result() | {:error, :invalid_dtmf_key}
  def send_dtmf(session, key) when is_pid(session) and is_binary(key) do
    if Keypad.dtmf_key?(key),
      do: control(fn -> Session.press(session, key) end),
      else: {:error, :invalid_dtmf_key}
  end

  @doc "Something for the voice to say: a delegation's answer, or with `nil` for the whole call."
  @impl CallTransport
  @spec send_commentary(pid(), String.t() | nil, String.t()) :: CallTransport.send_result()
  def send_commentary(session, delegation_id, text) when is_pid(session) and is_binary(text),
    do: control(fn -> Session.commentary(session, delegation_id, text) end)

  @doc "Ends the bridge, and with it the call's leg. Not a hangup: that is `hangup/3`."
  @impl CallTransport
  @spec close(pid()) :: :ok
  def close(session) when is_pid(session), do: Session.close(session)

  @doc "Ends a bridge the worker gave up attaching to; no exit signal follows."
  @impl CallTransport
  @spec stop(pid()) :: :ok
  def stop(session) when is_pid(session) do
    Process.unlink(session)
    Session.stop(session)
  end

  @doc """
  Asks the bridge of `session_id` to hang up its call, and answers at once:
  the carrier's own answer is the call's `session_closed`. The bridge's
  first hang-up stands, so a repeat asks its leg nothing more and is
  answered as the first was; what ends a call that never closes is the
  bridge going (`close/1`, `stop/1`). A bridge that is gone ended its call
  (the module doc): nothing to end.
  """
  @impl CallTransport
  @spec hangup(String.t(), CallTransport.credentials(), keyword()) ::
          CallTransport.hangup_result()
  def hangup(session_id, %{api_key: _key}, opts) when is_binary(session_id) and is_list(opts) do
    with :ok <- wired(opts), do: hang_up(session_id, opts)
  end

  @doc """
  The Manager's cleanup for a known session no worker owns: the same hangup,
  with no credential to resolve. `:ok`, a bridge already gone included.
  """
  @impl CallTransport
  @spec cleanup_hangup(String.t(), keyword()) :: CallTransport.cleanup_result()
  def cleanup_hangup(session_id, opts)
      when is_binary(session_id) and session_id != "" and is_list(opts) do
    with :ok <- wired(opts),
         {:ok, _accepted_or_ended} <- hang_up(session_id, opts),
         do: :ok
  end

  # -- the create ---------------------------------------------------------------

  defp wired(opts) do
    with :ok <- CallTransport.wired(opts) do
      case Keyword.fetch(opts, :grok_refused) do
        {:ok, reason} -> {:error, {:not_sent, reason}}
        :error -> :ok
      end
    end
  end

  defp check_request(request) do
    with :ok <- check(CallTransport.sendable_api_key?(request[:api_key]), :api_key),
         :ok <- check(present?(request[:model]), :model),
         :ok <- check(present?(request[:voice]), :voice),
         :ok <- check(present?(request[:instructions]), :instructions),
         :ok <- check(request[:context] == [], :context),
         :ok <- check(UsNumbers.e164?(request[:destination]), :destination),
         :ok <- check(UsNumbers.e164?(request[:caller_number]), :caller_number),
         :ok <- check(credential?(:username, request[:sip_username]), :sip_username),
         :ok <- check(credential?(:password, request[:sip_password]), :sip_password) do
      check(is_binary(request[:session_id]), :session_id)
    end
  end

  defp check(true, _field), do: :ok
  defp check(false, field), do: {:error, {:not_sent, {:invalid, field}}}

  defp present?(value), do: is_binary(value) and String.trim(value) != ""
  defp credential?(kind, value), do: CarrierProfile.check_credential(kind, value) == :ok

  defp start_session(request, opts) do
    names = names(opts)
    spec = {Session, session_opts(request, opts, names)}

    case DynamicSupervisor.start_child(names.sessions, spec) do
      {:ok, session} -> {:ok, session}
      {:error, reason} -> {:error, {:not_sent, {:bridge_not_started, reason}}}
    end
  catch
    :exit, {:noproc, _call} -> {:error, {:not_sent, :grok_sessions_not_running}}
  end

  defp session_opts(request, opts, names) do
    [
      request: request,
      caller: self(),
      registry: names.registry,
      url: XAIRealtimeClient.url(ws_base_url(opts), request.model),
      socket_opts: socket_opts(opts),
      server: server(opts),
      stun: Keyword.get(opts, :stun_address, @stun),
      helper_path: helper_path(opts)
    ] ++ Keyword.take(Keyword.get(opts, :grok_session, []), @session_seams)
  end

  defp helper_path(opts),
    do: Keyword.get_lazy(opts, :sip_helper_path, &PhoneLeg.default_binary_path/0)

  defp socket_opts(opts) do
    opts
    |> Keyword.take([:egress, :xai_connect_ms, :xai_handshake_read_ms])
    |> Enum.map(fn
      {:xai_connect_ms, ms} -> {:connect_ms, ms}
      {:xai_handshake_read_ms, ms} -> {:handshake_read_ms, ms}
      other -> other
    end)
  end

  defp server(opts) do
    address = Keyword.get(opts, :carrier_address, CarrierProfile.signalling_address())

    case Keyword.fetch(opts, :carrier_roots_pem) do
      {:ok, pem} -> Map.put(address, :roots_pem, pem)
      :error -> address
    end
  end

  # The bridge answers within its own two bounds; this wait covers one that
  # stops answering. An answer that never came may still have dialed.
  defp place(session) do
    Session.place(session, Limits.max_place_wait_ms())
  catch
    :exit, {:timeout, _call} -> {:error, {:unknown, :bridge_timeout}}
    :exit, {reason, _call} -> {:error, {:unknown, {:bridge_down, reason_kind(reason)}}}
  end

  # -- the call -----------------------------------------------------------------

  defp hang_up(session_id, opts) do
    case find(session_id, opts) do
      {:ok, session} -> control(fn -> Session.hangup(session) end, &gone/1)
      :none -> {:ok, {:already_ended, nil, @nothing_to_end}}
    end
  end

  # A bridge that is gone answers what it would have answered as it ended.
  defp gone(:noproc), do: {:ok, {:already_ended, nil, @nothing_to_end}}
  defp gone(:normal), do: {:ok, {:already_ended, nil, @nothing_to_end}}
  defp gone(reason), do: {:error, {:unknown, {:bridge_down, reason_kind(reason)}}}

  defp control(call), do: control(call, &unsent/1)

  # A control its bridge did not answer within the bridge's own wait
  # (`Limits.bridge_control_wait_ms/0`) is unknown; one already gone took
  # nothing.
  defp control(call, gone) do
    call.()
  catch
    :exit, {:timeout, _call} -> {:error, {:unknown, :bridge_timeout}}
    :exit, {reason, _call} -> gone.(reason)
  end

  defp unsent(reason) when reason in [:noproc, :normal], do: {:error, {:not_sent, :ended}}
  defp unsent(reason), do: {:error, {:unknown, {:bridge_down, reason_kind(reason)}}}

  # The registry goes with every bridge in it (`Grok.Supervisor`): with none
  # running, no bridge is.
  defp find(session_id, opts) do
    registry = names(opts).registry

    with pid when is_pid(pid) <- Process.whereis(registry),
         [{session, _value}] <- Registry.lookup(registry, session_id) do
      {:ok, session}
    else
      _none -> :none
    end
  end

  defp names(opts), do: Map.merge(@default_names, Keyword.get(opts, :grok_names, %{}))

  defp ws_base_url(opts),
    do: Keyword.get_lazy(opts, :xai_ws_base_url, &XAIRealtimeClient.ws_base_url/0)

  defp destinations(opts) do
    signalling = Keyword.get(opts, :carrier_address, CarrierProfile.signalling_address())
    stun = Keyword.get(opts, :stun_address, @stun)
    stun_url = if stun, do: ["stun://#{stun.host}:#{stun.port}"], else: []
    [ws_base_url(opts), "sips://#{signalling.host}:#{signalling.port}"] ++ stun_url
  end

  defp reason_kind(reason) when is_atom(reason), do: reason
  defp reason_kind(reason) when is_tuple(reason) and is_atom(elem(reason, 0)), do: elem(reason, 0)
  defp reason_kind(_reason), do: :exited
end
