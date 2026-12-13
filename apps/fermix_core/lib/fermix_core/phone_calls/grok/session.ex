defmodule FermixCore.PhoneCalls.Grok.Session do
  @moduledoc """
  The bridge of one Grok phone call (M108 §07): the process between the
  call's worker (`PhoneCalls.Call`, through `Grok.Transport`), the voice's
  socket (`Realtime.XAIRealtimeClient`) and the phone (`PhoneCalls.PhoneLeg`,
  which owns the `fermix-sip` helper). It owns the socket and the leg, both
  linked to it, traps exits, and is never restarted (`restart: :temporary`):
  a session that is gone has ended its call with it, since the leg's port
  closes as the session ends, and the end of the helper's stdin is its
  hang-up. Its callbacks are thin and never wait: every bound before the
  call is up is a timer (`Call.Timers`, its schedule injected), and every
  wait during the call is counted in the helper's 20 ms audio ticks.

  ## Its life

    1. `:idle`. Started by `Grok.Transport.create_session/2`, which then asks
       it to place the call (`place/2`) and waits, bounded, for the answer.
       It monitors that creator: one that dies before the answer ends it,
       its leg's port, and with it any call, closed as it ends.
    2. `:opening`, the voice first. The socket opens asynchronously; on its
       `session_created` the session's configuration goes
       (`Grok.Voice.session_update/2`, whose instructions end with the
       call's brief and how it opens: nothing is a conversation item), and
       its `session_updated` is the dial's turn. The whole is bounded by
       `Limits.voice_session_open_ms/0`. A socket that
       never opened (`Grok.Voice.connect_failure/1`), a vendor `error`, a
       turn detection other than server VAD or the bound passing answers
       the create `{:rejected, status, vendor}` (`status` `nil` for an
       error event) or `{:not_sent, reason}`: nothing was dialed.
    3. `:dialing`, one dial. The leg starts (a start error is `{:not_sent,
       reason}`) and dials once: the carrier's signalling address, the STUN
       server, the request's numbers and credentials, and the helper's own
       bound (`Limits.helper_call_limit_ms/0`). From the leg's `dialed` the
       Mac is kept awake for as long as the helper runs (the sleep guard,
       `Meetings.Caffeinate`), and nothing is held where the guard answers
       it has nothing to hold (off macOS, or a helper already gone). The
       leg's `trying` answers the create `{:ok, %{session_id: id,
       carrier_call_id: call_id}}`, `id` minted here at random. Before it, what the leg reports is the create's answer
       (`Grok.Carrier.unplaced/2`), as is `Limits.dial_report_wait_ms/0`
       passing (`{:unknown, _}`): the session then ends. Nothing is ever
       dialed twice.
    4. `:placed`. Until the worker attaches (`attach/2`), everything for it
       is held, in order and bounded (`Limits.max_unattached_messages/0`);
       nobody attaching within `Limits.unattached_bridge_ms/0`, or the
       bound passed, ends the session. An attach links it to the worker,
       sends `:attached`, then everything held. Every message to the worker
       is `{:phone_call_transport, session, payload}`, `payload` passed
       through the call's scrub (`PhoneCalls.SecretScrub`) over the API key
       and the connection's password.

  ## What the worker hears

  `{:event, event}` in the seam's vocabulary (`PhoneCalls.CallTransport`):
  `ringing`, `answered` and the carrier's own failures and ends
  (`Grok.Carrier`); the called party's each speech start, from the answer
  on; what the called party said and what the voice said,
  each once the called party has heard it, delegations, the voice's own
  finish and its errors (`Grok.Conversation`); keypad acknowledgements and
  refusals (`Grok.Carrier`). `{:invalid_frame, reason}` for a frame of the
  voice's that was no event. Then `{:closed, {:phone_leg, reason}}` once the
  leg is down, and the session stops: after a `session_closed` only where
  the carrier confirmed the end, its `seconds` how long the voice session
  was connected on the session's monotonic clock.

  ## Ends it decides itself

  Each hangs the leg up and is the word of the confirmed end that follows:
  the voice's socket going down mid-call (`voice_lost`, never a
  reconnect), an answered call with no audio from the carrier (`no_media`)
  and a voice that outran the call (`voice_overrun`: its play queue full, or
  more function calls than a call remembers). The worker's own hang-up is
  `close_requested`. The first cause stands.

  ## Controls

  `press/2` mints a key's id and has the leg send it; `commentary/3` is the
  worker's `send_commentary/3`; `hangup/1` asks the leg to hang up and
  answers at once, never waiting for the carrier; `close/1` and `stop/1`
  end the session without blocking their caller. None calls into the leg's
  `stop/1`, which waits. The three that are answered wait for that answer
  `Limits.bridge_control_wait_ms/0` at most.

  ## Seams and secrets

  Start options: `:request` (the seam's create request), `:caller` (the
  creator), `:registry` (where its id is registered), `:url` (the voice
  socket's), `:socket_opts` (the socket's egress and its two limits),
  `:server` and `:stun` (the carrier's addresses), `:helper_path`, and for a
  test `:client`, `:leg` and `:sleep_guard` (each `{module, extra_opts}`,
  by default `XAIRealtimeClient`, `PhoneLeg` and `Meetings.Caffeinate`),
  `:schedule` and `:monotonic`. The request, the key and the password with
  it, is dropped once the dial is written; `format_status/1` and `inspect/1`
  print none of it, nor the instructions, audio or anything said
  (`Session.Printable`).

  Each response the voice finishes is one provider call
  (`Providers.Telemetry.emit_call/3`, `agent: "phone_call_voice"`), on the
  call's `session_id` with its `parent_session`.
  """

  use GenServer, restart: :temporary

  require Logger

  alias FermixCore.Meetings.Caffeinate
  alias FermixCore.PhoneCalls.Call.Printable, as: CallPrintable
  alias FermixCore.PhoneCalls.Call.Timers
  alias FermixCore.PhoneCalls.Grok.Carrier
  alias FermixCore.PhoneCalls.Grok.Conversation
  alias FermixCore.PhoneCalls.Grok.Session.Printable
  alias FermixCore.PhoneCalls.Grok.Voice
  alias FermixCore.PhoneCalls.Limits
  alias FermixCore.PhoneCalls.PhoneLeg
  alias FermixCore.PhoneCalls.PhoneLeg.Dial
  alias FermixCore.PhoneCalls.SecretScrub
  alias FermixCore.Providers.Telemetry, as: ProviderTelemetry
  alias FermixCore.Realtime.XAIRealtimeClient

  @agent "phone_call_voice"
  @id_bytes 15

  @derive {Inspect, only: [:id, :phase, :carrier_call_id, :dialed?, :answered?, :cause]}
  defstruct [
    :id,
    :registry,
    :request,
    :model,
    :session_id,
    :parent_session,
    :url,
    :socket_opts,
    :server,
    :stun,
    :helper_path,
    :client,
    :leg_module,
    :sleep_guard,
    :scrub,
    :monotonic,
    :timers,
    :caller_ref,
    :from,
    :socket,
    :leg,
    :guard,
    :worker,
    :connected_ms,
    :carrier_call_id,
    :cause,
    :conversation,
    phase: :idle,
    dialed?: false,
    answered?: false,
    outbox: [],
    held: 0,
    keys: %{},
    next_key: 1,
    responses: %{}
  ]

  # --- public API ---------------------------------------------------------------

  @doc "Starts a session for one call (the module doc's start options)."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    unless is_pid(Keyword.fetch!(opts, :caller)), do: raise(ArgumentError, ":caller is a pid")
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Places the call and answers the create, within `timeout` (`t:CallTransport.create_result/0`)."
  @spec place(pid(), pos_integer()) :: term()
  def place(session, timeout) when is_pid(session) and is_integer(timeout) and timeout > 0,
    do: GenServer.call(session, :place, timeout)

  @doc "Attaches the session to `worker`, already linked to it: `:attached` and what was held follow."
  @spec attach(pid(), pid()) :: :ok
  def attach(session, worker) when is_pid(session) and is_pid(worker),
    do: GenServer.cast(session, {:attach, worker})

  @doc "Presses one keypad key: `{:ok, id}` once the leg took it."
  @spec press(pid(), String.t()) :: {:ok, String.t()} | {:error, {:not_sent, term()}}
  def press(session, key) when is_pid(session) and is_binary(key),
    do: GenServer.call(session, {:press, key}, Limits.bridge_control_wait_ms())

  @doc """
  Has the voice say `text`: as a delegation's answer, or for `nil` as the
  call's opening, in the reply asked for next (`Grok.Conversation`).
  """
  @spec commentary(pid(), String.t() | nil, String.t()) ::
          {:ok, String.t()} | {:error, {:not_sent | :unknown, term()}}
  def commentary(session, delegation_id, text) when is_pid(session) and is_binary(text) do
    GenServer.call(
      session,
      {:commentary, delegation_id, text},
      Limits.bridge_control_wait_ms()
    )
  end

  @doc """
  Asks the leg to hang up, and answers at once. The first cause stands, so
  once the call is hanging up a repeat asks the leg nothing more.
  """
  @spec hangup(pid()) :: {:ok, :accepted | {:already_ended, nil, map()}}
  def hangup(session) when is_pid(session),
    do: GenServer.call(session, :hangup, Limits.bridge_control_wait_ms())

  @doc "Ends the session; the attached worker hears `{:closed, :local_close}` first."
  @spec close(pid()) :: :ok
  def close(session) when is_pid(session), do: GenServer.cast(session, :close)

  @doc "Ends the session with no word to anyone."
  @spec stop(pid()) :: :ok
  def stop(session) when is_pid(session), do: GenServer.cast(session, :stop)

  # --- GenServer ------------------------------------------------------------------

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    state = build(opts)

    case Registry.register(state.registry, state.id, nil) do
      {:ok, _owner} -> {:ok, state}
      {:error, reason} -> {:stop, {:not_registered, reason}}
    end
  end

  @impl true
  def handle_call(:place, from, %{phase: :idle} = state),
    do: state |> open_voice(from) |> noreply()

  def handle_call({:press, key}, _from, state) do
    {answer, state} = press_key(state, key)
    reply(answer, state)
  end

  def handle_call({:commentary, delegation_id, text}, _from, state) do
    {answer, state} = say(state, delegation_id, text)
    reply(answer, state)
  end

  def handle_call(:hangup, _from, state) do
    {answer, state} = worker_hangup(state)
    reply(answer, state)
  end

  def handle_call(_other, _from, state), do: reply({:error, :unknown_request}, state)

  @impl true
  def handle_cast({:attach, worker}, state), do: state |> attached(worker) |> noreply()
  def handle_cast(:close, state), do: state |> deliver({:closed, :local_close}) |> done()
  def handle_cast(:stop, state), do: done(state)

  @impl true
  def handle_info({:xai_realtime_event, socket, event}, %{socket: socket} = state)
      when is_pid(socket),
      do: state |> voice_event(event) |> noreply()

  def handle_info({:xai_realtime_error, socket, reason}, %{socket: socket} = state)
      when is_pid(socket),
      do: state |> frame_error(reason) |> noreply()

  def handle_info({:phone_leg, leg, event}, %{leg: leg} = state) when is_pid(leg),
    do: state |> leg_event(event) |> noreply()

  def handle_info({:phone_call_timer, kind, token}, state) do
    case Timers.take(state.timers, kind, token) do
      {:fired, timers} -> %{state | timers: timers} |> expired(kind) |> noreply()
      :stale -> noreply(state)
    end
  end

  def handle_info({:EXIT, socket, reason}, %{socket: socket} = state) when is_pid(socket),
    do: %{state | socket: nil} |> voice_down(reason) |> noreply()

  # A leg gone with no word of its own (killed outright).
  def handle_info({:EXIT, leg, reason}, %{leg: leg} = state) when is_pid(leg),
    do: state |> leg_event({:down, {:leg_exited, CallPrintable.reason(reason)}}) |> noreply()

  # The worker is gone: nobody drives the call, and ending closes the leg.
  def handle_info({:EXIT, worker, _reason}, %{worker: worker} = state) when is_pid(worker),
    do: done(%{state | worker: nil})

  def handle_info({:DOWN, ref, :process, _caller, _reason}, %{caller_ref: ref} = state),
    do: state |> abandon(:creator_gone) |> noreply()

  # A leg that stopped or a sleep guard that ended with its helper.
  def handle_info(_other, state), do: noreply(state)

  @impl true
  def terminate(_reason, state) do
    close_socket(state)
    stop_guard(state)
    :ok
  end

  @doc """
  The session's status as a crash report or `:sys.get_status/1` prints it
  (`Session.Printable`): no key, password, instructions, audio or words.
  """
  @impl true
  def format_status(status) when is_map(status) do
    status
    |> Map.replace_lazy(:state, &Printable.state/1)
    |> Map.replace_lazy(:message, &Printable.message/1)
    |> Map.replace_lazy(:reason, &CallPrintable.reason/1)
  end

  defp noreply(%{phase: :done} = state), do: {:stop, :normal, state}
  defp noreply(state), do: {:noreply, state}

  defp reply(answer, %{phase: :done} = state), do: {:stop, :normal, answer, state}
  defp reply(answer, state), do: {:reply, answer, state}

  defp done(state), do: noreply(%{state | phase: :done})

  # --- the voice first ------------------------------------------------------------

  defp open_voice(state, from) do
    {client, extra} = state.client
    headers = XAIRealtimeClient.headers(state.request.api_key)

    opts =
      [url: state.url, headers: headers, parent: self(), async: true] ++
        state.socket_opts ++ extra

    state = %{state | phase: :opening, from: from}

    case client.start_link(opts) do
      {:ok, socket} -> arm(%{state | socket: socket}, :voice_open, Limits.voice_session_open_ms())
      {:error, reason} -> unplaced(state, {:not_sent, reason})
    end
  end

  defp voice_event(%{phase: :opening} = state, event), do: opening(state, event)

  defp voice_event(state, event),
    do: state |> observe(event) |> converse(&Conversation.voice(&1, event))

  defp opening(state, {:session_created, _id}) do
    request = state.request

    %{state | connected_ms: now(state)}
    |> send_voice(Voice.session_update(request.instructions, request.voice))
  end

  defp opening(%{connected_ms: at} = state, {:session_updated, %{turn_detection: detection}})
       when is_integer(at) and detection in [nil, "server_vad"],
       do: dial(state)

  defp opening(%{connected_ms: at} = state, {:session_updated, _other}) when is_integer(at),
    do: unplaced(state, {:not_sent, :turn_detection_refused})

  defp opening(state, {:error, error}), do: unplaced(state, {:rejected, nil, vendor(error)})
  defp opening(state, _not_yet), do: state

  defp vendor(error), do: Map.take(error, [:message, :code, :type])

  # A socket gone before the voice was ready proves nothing was dialed; once
  # the leg has dialed it is the voice lost.
  defp voice_down(%{phase: :opening} = state, {:error, %{__exception__: true} = error}),
    do: unplaced(state, Voice.connect_failure(error))

  defp voice_down(%{phase: :opening} = state, reason),
    do: unplaced(state, {:not_sent, {:voice_closed, CallPrintable.reason(reason)}})

  defp voice_down(%{phase: :dialing} = state, _reason), do: abandon(state, :voice_lost)
  defp voice_down(state, _reason), do: hang_up(state, "voice_lost")

  defp frame_error(%{phase: phase} = state, reason) when phase in [:dialing, :placed],
    do: deliver(state, {:invalid_frame, reason})

  defp frame_error(state, reason) do
    Logger.warning("phone call voice frame refused: #{inspect(CallPrintable.reason(reason))}")
    state
  end

  # --- one dial ---------------------------------------------------------------

  defp dial(state) do
    {leg_module, extra} = state.leg_module
    state = disarm(state, :voice_open)

    case leg_module.start_link([owner: self(), binary_path: state.helper_path] ++ extra) do
      {:ok, leg} -> write_dial(%{state | phase: :dialing, leg: leg})
      {:error, reason} -> unplaced(state, {:not_sent, reason})
    end
  end

  # The request, the password with it, is dropped once the dial is written.
  defp write_dial(state) do
    {leg_module, _extra} = state.leg_module
    request = state.request

    dial = %Dial{
      server: state.server,
      stun: state.stun,
      destination: request.destination,
      caller_number: request.caller_number,
      username: request.sip_username,
      password: request.sip_password,
      max_call_ms: Limits.helper_call_limit_ms()
    }

    case leg_module.dial(state.leg, dial) do
      :ok -> arm(%{state | request: nil}, :dial_report, Limits.dial_report_wait_ms())
      {:error, reason} -> unplaced(state, {:not_sent, {:dial_refused, reason}})
    end
  end

  defp leg_event(%{phase: :dialing} = state, {:dialed, os_pid}),
    do: guard_sleep(%{state | dialed?: true}, os_pid)

  defp leg_event(%{phase: :dialing} = state, {:trying, call_id}), do: placed(state, call_id)

  defp leg_event(%{phase: :dialing} = state, event),
    do: unplaced(state, Carrier.unplaced(event, state.dialed?))

  defp leg_event(%{phase: :placed} = state, event), do: call_event(state, event)
  defp leg_event(state, _event), do: state

  defp placed(state, call_id) do
    Process.demonitor(state.caller_ref, [:flush])

    %{state | phase: :placed, carrier_call_id: call_id, caller_ref: nil}
    |> answer_create({:ok, %{session_id: state.id, carrier_call_id: call_id}})
    |> disarm(:dial_report)
    |> arm(:unattached, Limits.unattached_bridge_ms())
  end

  # The create's answer before `trying`: the session then ends.
  defp unplaced(state, reason), do: %{answer_create(state, {:error, reason}) | phase: :done}

  # Ended before the call was placed, for `why`: nothing was dialed unless the
  # leg had said its dial was written.
  defp abandon(state, why) do
    result = if state.dialed?, do: {:unknown, why}, else: {:not_sent, why}
    unplaced(state, result)
  end

  defp answer_create(%{from: nil} = state, _result), do: state

  defp answer_create(state, result) do
    GenServer.reply(state.from, state.scrub.(result))
    %{state | from: nil}
  end

  # --- the call -----------------------------------------------------------------

  defp call_event(state, {:audio, pcmu}), do: tick(state, pcmu)

  defp call_event(state, :ringing), do: report(state, Carrier.progress(:ringing, state.id))

  defp call_event(state, :answered) do
    conversation = Conversation.call_answered(state.conversation)

    report(
      %{state | answered?: true, conversation: conversation},
      Carrier.progress(:answered, state.id)
    )
  end

  defp call_event(state, {:key_sent, id}) do
    {key, keys} = Map.pop(state.keys, id)
    report(%{state | keys: keys}, Carrier.key_sent(id, key))
  end

  defp call_event(state, {:key_failed, id, reason}),
    do: report(%{state | keys: Map.delete(state.keys, id)}, Carrier.key_failed(id, reason))

  defp call_event(state, :no_media), do: hang_up(state, "no_media")

  defp call_event(state, {:failed, failed}),
    do: Enum.reduce(Carrier.failed(state.id, failed, seconds(state)), state, &report(&2, &1))

  defp call_event(state, {:ended, ended}) do
    case Carrier.closed_reason(ended, state.cause) do
      nil -> state
      reason -> report(state, Carrier.closed(reason, seconds(state)))
    end
  end

  defp call_event(state, {:down, reason}) do
    state =
      %{stop_guard(state) | leg: nil, guard: nil} |> deliver({:closed, {:phone_leg, reason}})

    if is_pid(state.worker), do: %{state | phase: :done}, else: state
  end

  # One tick of the helper's clock, from the answer on: its frame goes to the
  # voice as it is, while there is one, and the conversation moves one tick.
  defp tick(%{answered?: true} = state, pcmu),
    do: state |> heard(pcmu) |> converse(&Conversation.tick/1)

  defp tick(state, _pcmu), do: state

  defp heard(%{socket: nil} = state, _pcmu), do: state

  defp heard(state, pcmu),
    do: send_voice(state, XAIRealtimeClient.encoded_audio_append_event(pcmu))

  defp converse(state, step) do
    {effects, conversation} = step.(state.conversation)
    Enum.reduce(effects, %{state | conversation: conversation}, &effect(&2, &1))
  end

  defp effect(state, {:send, event}), do: send_voice(state, event)
  defp effect(state, {:play, frame}), do: with_leg(state, &leg_call(state, :play, [&1, frame]))
  defp effect(state, :clear_line), do: with_leg(state, &leg_call(state, :clear, [&1]))
  defp effect(state, {:report, event}), do: report(state, event)
  defp effect(state, {:end, cause}), do: hang_up(state, cause)

  defp effect(state, {:warn, what}) do
    Logger.warning("phone call voice: #{inspect(what)}")
    state
  end

  # A call the session ends itself: the leg hangs up, and its confirmed end
  # carries `cause`. The first cause stands.
  defp hang_up(%{cause: nil, leg: leg} = state, cause) when is_pid(leg) do
    :ok = leg_call(state, :hangup, [leg])
    %{state | cause: cause}
  end

  defp hang_up(state, _cause), do: state

  # --- the worker -----------------------------------------------------------------

  defp attached(%{phase: :placed, worker: nil} = state, worker) do
    state = %{disarm(state, :unattached) | worker: worker}
    send(worker, {:phone_call_transport, self(), :attached})
    Enum.each(Enum.reverse(state.outbox), &send(worker, &1))
    state = %{state | outbox: [], held: 0}
    if is_nil(state.leg), do: %{state | phase: :done}, else: state
  end

  defp attached(state, _worker) do
    Logger.warning("phone call voice bridge refused a second attach")
    state
  end

  defp report(state, event), do: deliver(state, {:event, event})

  defp deliver(state, payload) do
    message = {:phone_call_transport, self(), state.scrub.(payload)}
    hold_or_send(state, message)
  end

  defp hold_or_send(%{worker: worker} = state, message) when is_pid(worker) do
    send(worker, message)
    state
  end

  # Nobody attached in time: the call is hung up as it is at the bound's end.
  defp hold_or_send(state, message) do
    if state.held < Limits.max_unattached_messages(),
      do: %{state | outbox: [message | state.outbox], held: state.held + 1},
      else: %{state | phase: :done}
  end

  defp press_key(%{leg: leg} = state, key) when is_pid(leg) do
    id = "k" <> Integer.to_string(state.next_key)

    case leg_call(state, :press, [leg, id, key]) do
      :ok ->
        {{:ok, id}, %{state | keys: Map.put(state.keys, id, key), next_key: state.next_key + 1}}

      {:error, reason} ->
        {{:error, {:not_sent, reason}}, state}
    end
  end

  defp press_key(state, _key), do: {{:error, {:not_sent, :ended}}, state}

  # A delegation's output is sent first, and the opening's reply first when it
  # is due now; whether that send went out is the answer. An opening owed for
  # later is taken: its reply is asked for once due (`Grok.Conversation`).
  defp say(%{socket: socket} = state, delegation_id, text) when is_pid(socket) do
    item_id = XAIRealtimeClient.new_item_id()

    case Conversation.commentary(state.conversation, delegation_id, text, item_id) do
      {:ok, effects, conversation} ->
        said(%{state | conversation: conversation}, effects, item_id)

      {:error, reason} ->
        {{:error, {:not_sent, reason}}, state}
    end
  end

  defp say(state, _delegation_id, _text), do: {{:error, {:not_sent, :voice_down}}, state}

  defp said(state, [], item_id), do: {{:ok, item_id}, state}

  defp said(state, [{:send, first} | effects], item_id),
    do: sent(voice_send(state, first), item_id, Enum.reduce(effects, state, &effect(&2, &1)))

  defp sent(:ok, item_id, state), do: {{:ok, item_id}, state}
  defp sent({:error, reason}, _item_id, state), do: {{:error, {:unknown, reason}}, state}

  defp worker_hangup(%{leg: leg} = state) when is_pid(leg),
    do: {{:ok, :accepted}, hang_up(state, "close_requested")}

  defp worker_hangup(state),
    do: {{:ok, {:already_ended, nil, %{message: nil, code: nil, type: nil}}}, state}

  # --- timers ---------------------------------------------------------------------

  defp expired(state, :voice_open), do: unplaced(state, {:not_sent, :voice_session_timeout})
  defp expired(state, :dial_report), do: abandon(state, :dial_report_timeout)
  defp expired(state, :unattached), do: %{state | phase: :done}

  defp arm(state, kind, ms), do: %{state | timers: Timers.arm(state.timers, kind, ms)}
  defp disarm(state, kind), do: %{state | timers: Timers.disarm(state.timers, kind)}

  # --- I/O ------------------------------------------------------------------------

  # A failed send is logged, never fatal: the socket's EXIT is its one
  # liveness signal.
  defp send_voice(state, event) do
    case voice_send(state, event) do
      :ok -> state
      {:error, reason} -> log_unsent(state, reason)
    end
  end

  defp voice_send(%{socket: nil}, _event), do: {:error, :voice_down}

  defp voice_send(state, event) do
    {client, _extra} = state.client
    client.send_event(state.socket, event)
  catch
    :exit, reason -> {:error, {:voice_exited, CallPrintable.reason(reason)}}
  end

  defp log_unsent(state, reason) do
    Logger.warning("phone call voice send failed: #{inspect(CallPrintable.reason(reason))}")
    state
  end

  defp leg_call(state, function, args) do
    {leg_module, _extra} = state.leg_module
    apply(leg_module, function, args)
  end

  defp with_leg(%{leg: leg} = state, call) when is_pid(leg) do
    :ok = call.(leg)
    state
  end

  defp with_leg(state, _call), do: state

  defp close_socket(%{socket: socket, client: {client, _extra}}) when is_pid(socket),
    do: client.close(socket)

  defp close_socket(_state), do: :ok

  # The Mac is kept awake while the helper runs, from the dial on.
  defp guard_sleep(state, os_pid) when is_integer(os_pid) and os_pid > 0 do
    {guard, opts} = state.sleep_guard

    case guard.start({:watch_pid, os_pid}, opts) do
      {:ok, held} -> %{state | guard: held}
      :inactive -> state
    end
  end

  defp guard_sleep(state, nil), do: state

  defp stop_guard(%{guard: nil} = state), do: state

  defp stop_guard(%{sleep_guard: {guard, _opts}} = state) do
    :ok = guard.stop(state.guard)
    %{state | guard: nil}
  end

  # One provider call for each response the voice finished.
  defp observe(state, {:response_created, response_id, _metadata}),
    do: %{state | responses: %{response_id => now(state)}}

  defp observe(state, {:response_done, response_id, status, usage}) do
    {started, responses} = Map.pop(state.responses, response_id)
    duration = max(0, now(state) - (started || now(state)))
    metadata = XAIRealtimeClient.provider_call(state.model, @agent, status, usage)

    :ok =
      ProviderTelemetry.emit_call(metadata, duration,
        session_id: state.session_id,
        parent_session: state.parent_session
      )

    %{state | responses: responses}
  end

  defp observe(state, _event), do: state

  # How long the voice session has been connected, in seconds.
  defp seconds(%{connected_ms: at} = state) when is_integer(at), do: (now(state) - at) / 1000

  # --- state ----------------------------------------------------------------------

  defp build(opts) do
    request = Keyword.fetch!(opts, :request)
    caller = Keyword.fetch!(opts, :caller)
    schedule = Keyword.get(opts, :schedule, &send_after/2)

    %__MODULE__{
      id: new_id(),
      registry: Keyword.fetch!(opts, :registry),
      request: request,
      model: Map.fetch!(request, :model),
      session_id: Map.fetch!(request, :session_id),
      parent_session: Map.fetch!(request, :parent_session),
      url: Keyword.fetch!(opts, :url),
      socket_opts: Keyword.get(opts, :socket_opts, []),
      server: Keyword.fetch!(opts, :server),
      stun: Keyword.fetch!(opts, :stun),
      helper_path: Keyword.fetch!(opts, :helper_path),
      client: Keyword.get(opts, :client, {XAIRealtimeClient, []}),
      leg_module: Keyword.get(opts, :leg, {PhoneLeg, []}),
      sleep_guard: Keyword.get(opts, :sleep_guard, {Caffeinate, []}),
      scrub: SecretScrub.scrubber([request.api_key, request.sip_password]),
      monotonic: Keyword.get(opts, :monotonic, &monotonic_ms/0),
      timers: Timers.new(schedule),
      caller_ref: Process.monitor(caller),
      conversation: Conversation.new(Map.fetch!(request, :instructions))
    }
  end

  # Random, never derived from anything of the call's.
  defp new_id,
    do: "grok_" <> (@id_bytes |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false))

  defp send_after(message, ms), do: Process.send_after(self(), message, ms)
  defp monotonic_ms, do: System.monotonic_time(:millisecond)
  defp now(state), do: state.monotonic.()
end
