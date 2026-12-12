defmodule FermixCore.PhoneCalls.OpenAILive.Sideband do
  @moduledoc """
  The sideband WebSocket of one GPT-Live SIP call: attached to the session
  `OpenAILive.create_session/2` returned, never starting one.

  `wss://api.openai.com/v1/live/sessions/{session_id}/attach`, with the same
  bearer header as the local voice client and its peer verification
  (`Realtime.OpenAILiveClient.start_options/2`). The telephone audio runs
  between the carrier and OpenAI; this socket carries control and events only.
  It refuses to send `session.start` (the session already started when the
  call was created) and `session.input_audio.append` (the call carries the
  media), and it discards the reflected audio the vendor mirrors here.

  ## Lifetime

  `start_link/1` links the sideband to its caller, the owner, and returns at
  once: the connection opens inside the sideband, so the owner keeps answering
  its own calls meanwhile. The TCP and TLS connect is bounded by
  `Limits.sideband_connect_ms/0` and each read of the upgrade response by
  `Limits.sideband_handshake_read_ms/0`. Those are per step; the owner bounds
  the whole attach with its own timer (`attach_deadline_ms/0` is their sum)
  and stops a sideband that has not reported `:attached` by then with
  `stop/1`. Both step limits are real timers, so `start_link/1` takes them
  from a caller whose far end is not the vendor.

  The sideband never reconnects. The vendor replays only the last 3 seconds on
  an attach (OpenAI, *Telephony and SIP*), so a second attach is not a resume,
  and whether to make one is not this module's decision.

  ## Messages to the owner

  Every message is `{:phone_call_transport, sideband_pid, payload}`, the
  seam's message (`t:PhoneCalls.CallTransport.message/0`), its payload
  passed whole through `OpenAILive.scrubber/1` over the call's API key and
  the further `:secrets` it was started with (its trunk password): no word
  the vendor sends (an error's message, a failure's, a close reason, an
  event of a type this module does not know, raw or not) reaches the owner
  holding either. The sideband keeps that function, never the secrets.

    * `:attached` — the upgrade succeeded. Events follow.
    * `{:attach_failed, reason}` — the attach did not happen. `reason` is
      `{:http_status, status, phrase}` (the vendor refused the upgrade),
      `{:transport, reason}` (connect, DNS, TLS or timeout) or
      `{:handshake, :accept_mismatch}`.
    * `{:event, event}` — one server event, normalized by `Events.normalize/1`,
      delivered once per server `event_id` (`Events.dedupe/2`), in arrival
      order. Reflected audio never arrives.
    * `{:invalid_frame, description}` — a frame that is not a JSON object, with
      a bounded description and never the raw frame.
    * `{:closed, reason}` — the attached socket ended. `reason` is
      `{:remote_close, code, text}`, `:connection_lost` (no close frame),
      `:local_close` (`close/1`) or `{:error, description}`. Whether
      `session.closed` arrived before it is what tells a confirmed finalization
      from an unconfirmed one.

  After `{:attach_failed, _}` or `{:closed, _}` the sideband exits. A close
  with code 1000, from either end, exits `:normal`; every other end (a failed
  attach, another close code, a dropped connection) exits with the WebSockex
  reason, so the owner traps exits (as `Realtime.LiveSessionServer` does) and
  acts on the message, which always arrives before the exit signal.
  """

  use WebSockex

  alias FermixCore.Net.Egress
  alias FermixCore.PhoneCalls.CallTransport
  alias FermixCore.PhoneCalls.Limits
  alias FermixCore.PhoneCalls.OpenAILive
  alias FermixCore.PhoneCalls.OpenAILive.Controls
  alias FermixCore.PhoneCalls.OpenAILive.Events
  alias FermixCore.Realtime.OpenAILiveClient

  @ws_base_url "wss://api.openai.com"
  @describe_limit 200

  # Never on this socket: the session started at creation, and the call is the
  # media path.
  @forbidden_types ["session.start", "session.input_audio.append"]

  @type send_result :: CallTransport.send_result()

  @doc "Where the production sideband attaches."
  @spec ws_base_url() :: String.t()
  def ws_base_url, do: @ws_base_url

  @doc "The owner's bound on a whole attach: connect plus one upgrade read."
  @spec attach_deadline_ms() :: pos_integer()
  def attach_deadline_ms, do: Limits.sideband_connect_ms() + Limits.sideband_handshake_read_ms()

  @doc """
  The attach URL for `session_id` under `base_url` (`ws_base_url/0` in
  production). The id is kept unchanged and only percent-encoded for the path.
  """
  @spec attach_url(String.t(), String.t()) :: String.t()
  def attach_url(base_url, session_id)
      when is_binary(base_url) and is_binary(session_id) and session_id != "" do
    encoded = URI.encode(session_id, &URI.char_unreserved?/1)
    String.trim_trailing(base_url, "/") <> "/v1/live/sessions/#{encoded}/attach"
  end

  @doc """
  Attaches to `opts[:session_id]` with `opts[:api_key]`, linked to the caller,
  which receives the messages above.

  `:ws_base_url` (default `ws_base_url/0`; which origin a build's calls use is
  the composition root's decision, handed down through
  `OpenAILive.Transport`) and `:egress` (default `Egress.active/0`). A
  destination the configured proxy would carry is refused
  (`{:error, :proxy_unsupported_transport}`): a WebSocket cannot tunnel, and
  nothing dials around the proxy. A key no request could carry
  (`CallTransport.sendable_api_key?/1`) is refused before dialing
  (`{:error, {:invalid, :api_key}}`). `:secrets` (default none) are the
  call's other credentials, scrubbed from every message beside the key.

  `:sideband_connect_ms` and `:sideband_handshake_read_ms` (defaults: the
  `Limits` of those names) bound the attach's two steps, as
  `connect_options/1` reads them. Production hands neither. A test that
  attaches to a local stand-in hands both its own arrival bound: a stand-in
  answers when a busy machine gets to it, which can be later than the vendor
  is given, and a limit that runs out first fails the attach under a test
  still waiting for it.
  """
  @spec start_link(keyword()) :: {:ok, pid()} | {:error, term()}
  def start_link(opts) when is_list(opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    api_key = Keyword.fetch!(opts, :api_key)
    secrets = opts |> Keyword.get(:secrets, []) |> secrets!()
    egress = Keyword.get_lazy(opts, :egress, &Egress.active/0)
    connect = connect_options(opts)

    url = attach_url(Keyword.get(opts, :ws_base_url, @ws_base_url), session_id)

    scrub = OpenAILive.scrubber([api_key | secrets])

    with :ok <- sendable_key(api_key),
         :ok <- Egress.ensure_direct(url, egress),
         {:ok, start_opts} <-
           OpenAILiveClient.start_options(url, OpenAILiveClient.headers(api_key)) do
      state = %{owner: self(), seen: Events.new_seen(), attached?: false, scrub: scrub}
      WebSockex.start_link(url, __MODULE__, state, start_opts ++ connect)
    end
    |> started(scrub)
  end

  @doc """
  How WebSockex is told to make one attach: in the sideband's own process, so
  `start_link/1` returns before the dial; a dial that fails reported through
  `handle_disconnect/2`; and the two step limits, under the names WebSockex
  reads. The limits are `opts[:sideband_connect_ms]` and
  `opts[:sideband_handshake_read_ms]`, each the `Limits` of its name when
  absent. One that is not a positive number of milliseconds raises.
  """
  @spec connect_options(keyword()) :: keyword()
  def connect_options(opts) when is_list(opts) do
    [
      async: true,
      handle_initial_conn_failure: true,
      socket_connect_timeout:
        step_limit!(opts, :sideband_connect_ms, &Limits.sideband_connect_ms/0),
      socket_recv_timeout:
        step_limit!(opts, :sideband_handshake_read_ms, &Limits.sideband_handshake_read_ms/0)
    ]
  end

  defp step_limit!(opts, key, default) do
    case Keyword.get_lazy(opts, key, default) do
      ms when is_integer(ms) and ms > 0 ->
        ms

      other ->
        raise ArgumentError,
              "a sideband's #{inspect(key)} must be a positive number of milliseconds, " <>
                "got: #{inspect(other)}"
    end
  end

  defp started({:ok, pid}, _scrub), do: {:ok, pid}
  defp started({:error, reason}, scrub), do: {:error, scrub.(reason)}

  # Never named in the error: each one is a credential.
  defp secrets!(secrets) when is_list(secrets) do
    if Enum.all?(secrets, &is_binary/1),
      do: secrets,
      else: raise(ArgumentError, "a sideband's :secrets must be strings")
  end

  # The upgrade request is written header by header, unchecked: a key with a
  # line break would add a header of its own.
  defp sendable_key(api_key) do
    if CallTransport.sendable_api_key?(api_key), do: :ok, else: {:error, {:invalid, :api_key}}
  end

  @doc """
  Sends one client event, once. `{:ok, event_id}` means the frame was written
  to the socket; the vendor's acknowledgement (or `error`) arrives as an event.
  `{:error, {:not_sent, _}}` means it provably was not written;
  `{:error, {:unknown, _}}` that it may have been, and must not be sent again.
  """
  @spec send_event(pid(), map()) :: send_result()
  def send_event(sideband, %{type: type}) when is_pid(sideband) and type in @forbidden_types,
    do: {:error, {:not_sent, {:forbidden_on_sideband, type}}}

  def send_event(sideband, %{type: type, event_id: event_id} = event)
      when is_pid(sideband) and is_binary(type) and is_binary(event_id) do
    case Jason.encode(event) do
      {:ok, payload} -> write(sideband, payload, event_id)
      {:error, %Jason.EncodeError{}} -> {:error, {:not_sent, :encode_failed}}
    end
  end

  @doc """
  Presses one keypad key, once, with a fresh correlating `event_id`.
  `{:ok, event_id}` when written; wait for `Call.Keypad.dtmf_outcome/2` to
  read `:acknowledged` before the next key, and never resend on a missing one.
  """
  @spec send_dtmf(pid(), String.t()) :: send_result() | {:error, :invalid_dtmf_key}
  def send_dtmf(sideband, key) when is_pid(sideband) and is_binary(key) do
    with {:ok, event} <- Controls.dtmf_event(Controls.new_event_id(), key) do
      send_event(sideband, event)
    end
  end

  @doc "A delegation's result to speak (`delegation_id` as the vendor sent it)."
  @spec send_commentary(pid(), String.t() | nil, String.t()) :: send_result()
  def send_commentary(sideband, delegation_id, content) when is_pid(sideband) do
    send_event(
      sideband,
      Controls.commentary_event(Controls.new_event_id(), delegation_id, content)
    )
  end

  @doc """
  Closes the socket with a normal close frame. The owner receives
  `{:closed, :local_close}` and the sideband exits `:normal`. Closing the
  socket is not ending the call: that is `session.close` or the hangup control.
  """
  @spec close(pid()) :: :ok
  def close(sideband) when is_pid(sideband), do: WebSockex.cast(sideband, :close)

  @doc """
  Stops a sideband at once, for an attach that outlived its deadline. It is
  unlinked first, so the owner gets no exit signal for it; a message it sent
  just before the stop can still be in the owner's mailbox, and the owner
  ignores anything from a sideband it has stopped.
  """
  @spec stop(pid()) :: :ok
  def stop(sideband) when is_pid(sideband) do
    Process.unlink(sideband)
    Process.exit(sideband, :kill)
    :ok
  end

  @impl true
  def handle_connect(_conn, state) do
    notify(state, :attached)
    {:ok, %{state | attached?: true}}
  end

  @impl true
  def handle_frame({:text, payload}, state) when is_binary(payload) do
    case Jason.decode(payload) do
      {:ok, %{} = event} ->
        {:ok, deliver(event, state)}

      {:ok, other} ->
        notify(state, {:invalid_frame, {:not_an_object, describe(other, state.scrub)}})
        {:ok, state}

      {:error, error} ->
        notify(state, {:invalid_frame, {:decode_failed, Exception.message(error)}})
        {:ok, state}
    end
  end

  def handle_frame({:binary, payload}, state) do
    notify(state, {:invalid_frame, {:binary, byte_size(payload)}})
    {:ok, state}
  end

  @impl true
  def handle_cast(:close, state), do: {:close, state}

  @impl true
  def handle_disconnect(%{reason: reason}, %{attached?: false} = state) do
    notify(state, {:attach_failed, attach_failure(reason, state.scrub)})
    {:ok, state}
  end

  def handle_disconnect(%{reason: reason}, state) do
    notify(state, {:closed, close_reason(reason, state.scrub)})
    {:ok, state}
  end

  defp write(sideband, payload, event_id) do
    case WebSockex.send_frame(sideband, {:text, payload}, Limits.sideband_send_ms()) do
      :ok -> {:ok, event_id}
      {:error, error} -> send_failure({:error, error})
    end
  catch
    :exit, reason -> send_failure({:exit, reason})
  end

  @doc """
  What a send that failed says, in fixed words: never the frame (call
  content), a client's error struct or an exit reason's text, any of which
  could carry what the call said or a credential. `{:not_sent, _}` when the
  frame provably was not written (`:sideband_down`, `{:not_connected, state}`,
  `{:frame_encode, reason}`), `{:unknown, _}` when it may have been
  (`:send_timeout`, `{:send_failed, kind}`, `{:sideband_exited, kind}`).
  `WebSockex.send_frame/3` exits `{reason, {WebSockex, :call, [pid, frame]}}`
  when its call fails: a sideband already gone was never written to, one that
  timed out or died under the call may have been.
  """
  @spec send_failure({:error, term()} | {:exit, term()}) ::
          {:error, {:not_sent, term()} | {:unknown, term()}}
  def send_failure({:error, %WebSockex.NotConnectedError{connection_state: state}}),
    do: {:error, {:not_sent, {:not_connected, kind(state)}}}

  def send_failure({:error, %WebSockex.FrameEncodeError{reason: reason}}),
    do: {:error, {:not_sent, {:frame_encode, kind(reason)}}}

  def send_failure({:error, error}), do: {:error, {:unknown, {:send_failed, kind(error)}}}
  def send_failure({:exit, {:noproc, _call}}), do: {:error, {:not_sent, :sideband_down}}
  def send_failure({:exit, {:timeout, _call}}), do: {:error, {:unknown, :send_timeout}}

  def send_failure({:exit, {reason, _call}}),
    do: {:error, {:unknown, {:sideband_exited, kind(reason)}}}

  def send_failure({:exit, reason}), do: {:error, {:unknown, {:sideband_exited, kind(reason)}}}

  # A term's kind, never its contents: an atom, a struct's module, a tuple's
  # leading atom.
  defp kind(atom) when is_atom(atom), do: atom
  defp kind(%{__struct__: module}), do: module

  defp kind(tuple) when is_tuple(tuple) and tuple_size(tuple) > 0 and is_atom(elem(tuple, 0)),
    do: elem(tuple, 0)

  defp kind(_other), do: :other

  defp deliver(event, state) do
    case Events.dedupe(state.seen, event) do
      :duplicate -> state
      {:new, seen} -> forward(Events.normalize(event), %{state | seen: seen})
    end
  end

  defp forward({:reflected_audio, _direction}, state), do: state

  defp forward(event, state) do
    notify(state, {:event, withhold_key_refusal(event)})
    state
  end

  # The create's rule for a refused key (`OpenAILive.key_refusal/2`), on the
  # events that carry the vendor's error words.
  defp withhold_key_refusal({kind, %{code: code, message: message} = error})
       when kind in [:vendor_error, :call_failed] do
    case OpenAILive.key_refusal(code, message) do
      {:withhold, sentence} -> {kind, %{error | message: sentence}}
      :keep -> {kind, error}
    end
  end

  defp withhold_key_refusal(event), do: event

  defp attach_failure(%WebSockex.RequestError{code: code, message: phrase}, _scrub),
    do: {:http_status, code, phrase}

  defp attach_failure(%WebSockex.ConnError{original: original}, _scrub),
    do: {:transport, original}

  defp attach_failure(%WebSockex.HandshakeError{}, _scrub), do: {:handshake, :accept_mismatch}
  defp attach_failure(other, scrub), do: {:transport, describe(other, scrub)}

  defp close_reason({:remote, :normal}, _scrub), do: {:remote_close, 1000, ""}
  defp close_reason({:remote, code, text}, _scrub), do: {:remote_close, code, text}
  defp close_reason({:remote, :closed}, _scrub), do: :connection_lost
  defp close_reason({:local, :normal}, _scrub), do: :local_close
  defp close_reason({:local, _code, _text}, _scrub), do: :local_close
  defp close_reason({:error, error}, scrub), do: {:error, describe(error, scrub)}
  defp close_reason(other, scrub), do: {:error, describe(other, scrub)}

  # Scrubbed before it is cut, so no secret is left half there.
  defp describe(term, scrub),
    do: term |> scrub.() |> inspect(limit: 5, printable_limit: @describe_limit)

  defp notify(%{owner: owner, scrub: scrub}, payload),
    do: send(owner, {:phone_call_transport, self(), scrub.(payload)})
end
