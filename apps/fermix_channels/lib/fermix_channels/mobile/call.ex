defmodule FermixChannels.Mobile.Call do
  @moduledoc """
  A phone's voice call (M87): the phone's adapter of the shared voice
  component, one process per call under the mobile subtree, registered by the
  phone's device id.

  The call channel rides the phone's mobile session (`call_open`,
  `call_line`, `call_audio`, `call_close`; `priv/mobile/PROTOCOL.md`, *Calls
  from the phone*). Each `call_line` carries one object of the Realtime wire
  (`priv/realtime/PROTOCOL.md`), word for word, and audio travels as raw PCM16;
  this process converts it to and from the voice session's base64 here, and
  nowhere else. It is the `CallClient`'s adapter process, so the voice session's
  companion: the session's frames arrive in this mailbox as `{:realtime,
  event}`, and the verbs are called from here. The call's endpoint is
  `{:phone, device_id}`, or `{:computer, device_id}` for a linked computer
  whose engine bridges its app's `realtime.sock` to this channel over its
  desktop session (M97 §9.2, D18): the same process, lease and bounds, with
  the two differences below.

  ## A computer's call

  A computer's session carries its chat and its settings as well as the
  call, so a session gone silent mid-call ends the call, never the session
  (D20): the call ends `link_too_slow`, with that error line first, as a link
  too slow for audio does, and the session stays up. A computer's call takes
  no camera (`Endpoint.camera?/1`) and no screen (D21), and runs on whatever
  engine the server's voice setting names (D19). Everything else, the 20 s
  window across a session that closed, the numbered controls, the playback
  credit, the lease and its `held_by`, is the phone's.

  ## The call belongs to the device, not to a session

  One mobile session is attached at a time, and frames from any other are
  dropped. A closed session, whatever its close code, detaches the call, and
  so does one gone silent: while the phone holds audio it reports on (every
  100 ms), 1.5 s with no call frame from its session is a link that died
  without closing, which the call lets go as a `:DOWN` would and tells to
  close (`{:mobile_call_silent, call}`). The primary keeps the call for a
  20 s window from the detach, and the phone's next
  session re-attaches it with `call_open{resume: true}`. `call_attached` tells
  it the call's state as held here (muted, the last control applied), lines
  that came while it was away follow, and the phone re-sends any control after
  that. A control line is numbered (`control_seq`, rising per call) and states
  its result, so a repeat is dropped harmlessly. The Realtime handshake belongs
  to the call: a `client_hello` on a call whose handshake never completed is
  its first, one again at the negotiated version is answered again, and one
  at another version is refused.

  Only these end a call: the phone's `call_close` or the Realtime `call_stop`,
  a Realtime error that would close the Mac's socket, the window running out
  (`lost`), a link too slow for a call (`link_too_slow`), revocation
  (`revoked`: the call's hand-offs still running are cancelled first, since
  they run as `voice`, not as the device, and a removed phone's work must not
  finish into the chat), and an unknown device or a primary that moved on
  (`{:call_end, reason}`). A primary that restarted holds no call, so a resume
  is answered `unknown_call` (`open/5`). Nothing about a call closes the
  phone's session or its chat. A call's `call_close` goes out only once the
  call holds nothing: its voice session has exited, so the home's call is
  free (unless its stop ran past the client's deadline, the one case it is
  left to end on its own), and the call has given up the device's name, so the
  device's next `call_open`, however soon, starts a new call.

  ## The media path

  Audio going down waits in `CallAudio` (the 300 ms age bound, 1 s of
  playback credit, 5 s behind ends the call). The phone reports
  `playback_progress` on every engine against the `playback_id` every
  `call_audio` carries: Grok's own on a Grok call, minted here (`m<n>`, a new
  one after each `playback_stop`) otherwise. A report is checked here on every
  engine as the session checks it (an unknown id, a regression, a value past
  what was sent end the call with that reason) and goes on to the session only
  on Grok. A stop and a resume settle the credit (`CallAudio`): the phone
  never reports what it dropped at the stop, or what was in flight when its
  link went. On a Grok call, audio the phone never heard (sent and unreported
  when it went, or aged out while it was away) is interrupted once a detach,
  cut at what was heard: Grok ends a call whose audio goes unacknowledged for
  2 s, and paces a phone's audio so closely that little waits here to age
  out. Audio going up that waited here 300 ms is dropped.
  Every frame goes to the session as `{:mobile_call, pid, :control | :stop |
  :audio, event}`, which the session writes ahead of everything else it has
  queued, controls first (`Mobile.Session`); `:stop` is the `playback_stop`
  line, which tells the session to drop this call's audio queued before it.

  A detach and a resume go on the call's trace, the one the voice session's
  `call_ready` names: `[:fermix, :voice_live, :phone_detached]`, and
  `[:fermix, :voice_live, :phone_resumed]` whose `duration_ms` is the gap.

  ## The camera

  The camera (M87 Phase 2) is the Realtime wire's v4 `camera` on a
  `call_line`, numbered as any control and reconciled through
  `call_attached.camera`; it is taken from a phone whose `client_hello` said
  it has one (`CallClient`). The owner's `camera_share` is the call's
  config's, read when the call opens and kept for its life: `camera{on: true}`
  while it is off is refused alone with `camera_off`, and the call goes on
  with the camera off. Its stills ride `call_frame`, one JPEG each, and go on
  to the voice session as the camera's newest frame (`CallClient.frame/4`,
  `SessionControl.frame/2`), which a task carries only while it is fresh. A
  frame is taken only from the attached session, only while the camera is
  on, and within the call's bounds (`CallFrames`); any other is dropped,
  counted by why, with a log line at the first drop of each kind and every
  20th, and the call goes on. A detach lets the session's frame go (the
  camera stays on, and the phone's next frame after the resume is taken), as
  Camera off does. A frame's bytes are never kept here or logged.

  ## Staying responsive

  The mobile session never waits on this process: everything reaches it as a
  message, so a call that blocks cannot hold up the phone's socket or its
  chat. What this process itself waits on is bounded: `call_start` by the
  guard's start bound and `SessionControl`'s, and `cancel_task` and
  `call_stop`, which wait without a timeout of their own, by the client's
  deadline (`CallClient`, `deadline_ms`). A crash or a kill of this process
  leaves its session to `SessionGuard`, which tears it down and so frees the
  home's call.
  """

  use GenServer, restart: :temporary

  require Logger

  alias FermixChannels.Mobile.CallAudio
  alias FermixCore.Realtime.CallClient
  alias FermixCore.Realtime.Config
  alias FermixCore.Realtime.Endpoint
  alias FermixCore.Realtime.LiveTelemetry
  alias FermixCore.Realtime.Protocol
  alias FermixCore.Realtime.SessionGuard

  @calls FermixChannels.Mobile.Calls
  @call_supervisor FermixChannels.Mobile.CallSupervisor
  @window_ms 20_000
  # A phone that holds unplayed audio reports on it every 100 ms, and its
  # microphone streams too: 1.5 s with no call frame at all is a link that
  # died without closing. Under Grok's 2 s unreported-audio stall, so a Grok
  # call is detached (and its unheard reply interrupted) before the session
  # gives up on it, and far under the 5 s that ends a link too slow.
  @quiet_ms 1_500
  @deadline_ms 20_000
  @max_held_lines 512
  @max_emitted 256
  @task_unsettled ~w(pending running)
  # What a client may give a call besides the device, the call and its session.
  @client_opts [:session_module, :session_starter, :session_supervisor, :session_guard]
  # The endpoints whose calls ride a mobile session.
  @endpoint_kinds [:phone, :computer]

  @typedoc "Where a call's frames go: a phone's or a computer's mobile session."
  @type session :: pid()

  @typedoc "Whose call it is: a phone's, or a linked computer's (M97 D18)."
  @type endpoint :: {:phone, String.t()} | {:computer, String.t()}

  @typedoc "Why a call channel ended, as `call_close.reason` says it."
  @type ending :: String.t()

  # -- the mobile session's side ------------------------------------------------

  @doc """
  What a device's `hello_ack` says of calls (`caps.call`), for its endpoint
  (`{:phone, id}`, or `{:computer, id}` on a computer's desktop session):
  whether this primary serves one, why not when it does not, the Realtime
  version window a call needs (`min_version` is the configured engine's
  floor), and whether it takes the camera: a phone's, on a task engine while
  the owner's `camera_share` is on; a computer's, never.
  """
  @spec caps(endpoint()) :: map()
  def caps({kind, _id} = endpoint) when kind in @endpoint_kinds,
    do: caps(Config.current(), voice_running?(SessionGuard), endpoint)

  @doc "`caps/1` for a given config and runtime, pure."
  @spec caps(Config.t(), boolean(), endpoint()) :: map()
  def caps(%Config{} = config, running?, {kind, _id} = endpoint)
      when is_boolean(running?) and kind in @endpoint_kinds do
    base = %{
      "min_version" => CallClient.engine_min_protocol_version(config),
      "max_version" => Protocol.protocol_version(),
      "camera" =>
        Endpoint.camera?(endpoint) and Config.hands_off_tasks?(config) and config.camera_share?
    }

    with :ok <- readiness(config, running?),
         :ok <- Endpoint.admit_engine(endpoint, config.engine) do
      Map.put(base, "available", true)
    else
      {:error, reason} -> Map.merge(base, %{"available" => false, "reason" => to_string(reason)})
    end
  end

  @doc """
  Whether Talk to Fermix serves a call here now: on in the settings, its key
  present, and its runtime running (a setting turned on waits for a restart).
  Read at `hello_ack` and again at every `call_open`.
  """
  @spec readiness(Config.t(), boolean()) :: :ok | {:error, :voice_off | :no_key}
  def readiness(%Config{} = config, running?) when is_boolean(running?) do
    cond do
      not config.enabled? -> {:error, :voice_off}
      not Config.api_key_present?(config) -> {:error, :no_key}
      not running? -> {:error, :voice_off}
      true -> :ok
    end
  end

  @doc """
  A device's `call_open`, for its endpoint (`{:phone, id}` or `{:computer,
  id}`; the call is registered by the id). A new call always goes to the
  supervisor, which starts it, or hands the open to the device's call
  already running (which refuses a second call, and re-attaches its own). A
  resume goes to the device's call; one of a call this primary does not hold
  (it restarted, or the window ran out) is answered `{:close, "unknown_call"}`
  for the session to write. `opts`: `:calls` and `:call_supervisor` (the
  registry and the supervisor), and `:call_options` given each new call.
  """
  @spec open(endpoint(), session(), String.t(), boolean(), keyword()) ::
          :ok | {:close, ending()}
  def open({kind, device_id} = endpoint, session, call_id, resume?, opts)
      when kind in @endpoint_kinds and is_binary(device_id) and is_pid(session) and
             is_binary(call_id) and is_boolean(resume?) and is_list(opts) do
    if resume?,
      do: resume(calls(opts), device_id, session, call_id),
      else: start(endpoint, session, call_id, opts)
  end

  @doc """
  A phone's `call_line`, `call_audio` or `call_close`, handed to the device's
  call with when the session read it. With no call, a `call_close` is answered
  `{:close, "unknown_call"}` and anything else is dropped.
  """
  @spec deliver(String.t(), session(), String.t(), map(), binary(), keyword()) ::
          :ok | {:close, ending()}
  def deliver(device_id, session, type, header, bytes, opts)
      when is_binary(device_id) and is_pid(session) and is_binary(type) and is_map(header) and
             is_binary(bytes) and is_list(opts) do
    at = Keyword.get(opts, :clock, &monotonic_ms/0).()
    pass(calls(opts), device_id, {:call_frame, session, type, header, bytes, at})
  end

  defp pass(calls, device_id, {:call_frame, _session, type, _header, _bytes, _at} = frame) do
    case lookup(calls, device_id) do
      {:ok, call} -> tell(call, frame)
      :none when type == "call_close" -> {:close, "unknown_call"}
      :none -> :ok
    end
  end

  @doc """
  Tells the device's call, if it has one, that it cannot go on: `{:mobile_revoked,
  device_id}` (the device was removed) or `{:call_end, reason}` (an unknown
  device, a primary that moved on). A registry that does not run holds no call.
  """
  @spec notify(GenServer.server(), String.t(), term()) :: :ok
  def notify(calls \\ @calls, device_id, message) when is_binary(device_id) do
    case lookup(calls, device_id) do
      {:ok, call} -> tell(call, message)
      :none -> :ok
    end
  end

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    name = {:via, Registry, {Keyword.fetch!(opts, :calls), Keyword.fetch!(opts, :device_id)}}
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  defp start({_kind, device_id} = endpoint, session, call_id, opts) do
    spec =
      {__MODULE__,
       Keyword.merge(Keyword.get(opts, :call_options, []),
         calls: calls(opts),
         device_id: device_id,
         endpoint: endpoint,
         call_id: call_id,
         start_opts: opts
       )}

    case DynamicSupervisor.start_child(
           Keyword.get(opts, :call_supervisor, @call_supervisor),
           spec
         ) do
      {:ok, call} -> tell(call, {:call_open, session, call_id, false})
      {:error, {:already_started, call}} -> tell(call, {:call_open, session, call_id, false})
      {:error, reason} -> refused_start(endpoint, reason)
    end
  end

  defp resume(calls, device_id, session, call_id) do
    case lookup(calls, device_id) do
      {:ok, call} -> tell(call, {:call_open, session, call_id, true})
      :none -> {:close, "unknown_call"}
    end
  end

  defp refused_start(endpoint, reason) do
    Logger.error(
      "voice: a call from #{Endpoint.format(endpoint)} could not start: #{inspect(reason)}"
    )

    {:close, "ended"}
  end

  defp lookup(calls, device_id) do
    if GenServer.whereis(calls),
      do: live_call(Registry.lookup(calls, device_id)),
      else: :none
  end

  # The registry forgets a call a moment after it exits; until then, its entry
  # is no call.
  defp live_call([{call, _value}]) do
    if Process.alive?(call), do: {:ok, call}, else: :none
  end

  defp live_call([]), do: :none

  defp tell(call, message) do
    send(call, message)
    :ok
  end

  defp calls(opts), do: Keyword.get(opts, :calls, @calls)

  # -- the call -------------------------------------------------------------------

  @impl true
  def init(opts) do
    {kind, device_id} = endpoint = Keyword.fetch!(opts, :endpoint)
    true = kind in @endpoint_kinds and device_id == Keyword.fetch!(opts, :device_id)

    {:ok,
     %{
       calls: Keyword.fetch!(opts, :calls),
       device_id: device_id,
       call_id: Keyword.fetch!(opts, :call_id),
       endpoint: endpoint,
       start_opts: Keyword.fetch!(opts, :start_opts),
       # The word that ended the device's call (`notify/3`), once one has.
       last_word: nil,
       config: nil,
       client: nil,
       attached: nil,
       window: nil,
       control_seq: 0,
       muted?: false,
       held_lines: :queue.new(),
       held_count: 0,
       audio: CallAudio.new(),
       minted: 1,
       detach_interrupted?: false,
       delegations: %{},
       trace: nil,
       detached_at: nil,
       heard_at: nil,
       link_watch: nil,
       clock: Keyword.get(opts, :clock, &monotonic_ms/0),
       config_source: Keyword.get(opts, :config, &Config.current/0),
       ready: Keyword.get(opts, :ready, &readiness(&1, voice_running?(SessionGuard))),
       window_ms: Keyword.get(opts, :window_ms, @window_ms),
       quiet_ms: Keyword.get(opts, :quiet_ms, @quiet_ms),
       deadline_ms: Keyword.get(opts, :deadline_ms, @deadline_ms),
       task_supervisor: Keyword.get(opts, :task_supervisor, FermixCore.Realtime.TaskSupervisor),
       client_opts: Keyword.take(opts, @client_opts)
     }}
  end

  @impl true
  def handle_info({:call_open, session, call_id, resume?}, state),
    do: open_call(session, call_id, resume?, state)

  def handle_info({:call_frame, session, "call_close", %{"call_id" => id}, _bytes, _at}, state),
    do: close_from(session, id, state)

  def handle_info({:call_frame, session, type, %{"call_id" => id} = header, bytes, at}, state) do
    if attached_session?(state, session) and id == state.call_id,
      do: phone_frame(type, header, bytes, at, %{state | heard_at: state.clock.()}),
      else: {:noreply, stray_frame(type, state)}
  end

  def handle_info({:realtime, event}, state), do: {:noreply, deliver_server_event(state, event)}

  def handle_info({:DOWN, ref, :process, _pid, reason}, state), do: down(ref, reason, state)

  def handle_info({:window_expired, token}, %{window: %{token: token}} = state),
    do: finish(state, "lost")

  def handle_info({:link_quiet, token}, %{link_watch: %{token: token}} = state),
    do: {:noreply, link_quiet(%{state | link_watch: nil})}

  def handle_info({:link_quiet, _stale}, state), do: {:noreply, state}

  def handle_info({:mobile_revoked, _device_id} = word, state),
    do: revoke(%{state | last_word: word})

  def handle_info({:call_end_now, ending}, state), do: finish(state, ending)

  def handle_info({:call_end, reason} = word, state) do
    Logger.info("voice: #{who(state)}'s call ended: #{inspect(reason)}")
    finish(%{state | last_word: word}, "ended")
  end

  def handle_info(message, state) do
    Logger.debug("voice: a phone call ignored #{inspect(message, limit: 5)}")
    {:noreply, state}
  end

  # A crash report, and `:sys.get_status/1`, print the state and the message
  # being handled: the voice's audio waiting for the phone, and a frame's raw
  # tail (a still, the microphone), print as their sizes, never their bytes.
  @impl true
  def format_status(status) do
    status
    |> Map.replace_lazy(:state, &printable_state/1)
    |> Map.replace_lazy(:message, &printable_message/1)
  end

  defp printable_state(%{audio: %CallAudio{} = audio} = state),
    do: %{state | audio: CallAudio.printable(audio)}

  defp printable_state(state), do: state

  defp printable_message({:call_frame, session, type, header, bytes, at}) when is_binary(bytes),
    do: {:call_frame, session, type, header, {:bytes, byte_size(bytes)}, at}

  defp printable_message(message), do: message

  # -- opening and attaching ----------------------------------------------------------

  defp open_call(session, call_id, false, %{config: nil, call_id: call_id} = state) do
    config = state.config_source.()

    case state.ready.(config) do
      :ok -> {:noreply, attach(%{state | config: config}, session, false)}
      {:error, reason} -> refuse_open(session, call_id, reason, state)
    end
  end

  defp open_call(session, call_id, _resume?, %{call_id: call_id} = state),
    do: {:noreply, attach(state, session, true)}

  defp open_call(session, call_id, true, state) do
    send_control(session, close_event(call_id, "unknown_call"))
    {:noreply, state}
  end

  # One call per phone: a second while this one runs is told where the call is.
  defp open_call(session, call_id, false, state) do
    held_by = Endpoint.format(state.endpoint)

    send_control(
      session,
      line_event(call_id, CallClient.error_frame({:call_in_progress, held_by}))
    )

    send_control(session, close_event(call_id, "ended"))
    {:noreply, state}
  end

  defp refuse_open(session, call_id, reason, state) do
    :ok = give_up_name(state)
    send_control(session, line_event(call_id, CallClient.error_frame(reason)))
    send_control(session, close_event(call_id, "ended"))
    :ok = hand_on(state)
    {:stop, :normal, state}
  end

  defp attach(state, session, resumed?) do
    :ok = report_resume(state)
    state = state |> release_attached() |> cancel_window() |> cancel_link_watch()
    ref = Process.monitor(session)

    # What was in flight when the link went is never reported played.
    state = %{
      state
      | attached: %{session: session, ref: ref},
        audio: CallAudio.settle(state.audio),
        detach_interrupted?: false,
        detached_at: nil
    }

    send_control(session, %{
      "t" => "call_attached",
      "call_id" => state.call_id,
      "resumed" => resumed?,
      "muted" => state.muted?,
      "camera" => camera_on?(state),
      "control_seq" => state.control_seq
    })

    state |> release_held_lines() |> pump()
  end

  defp release_attached(%{attached: %{ref: ref}} = state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    %{state | attached: nil}
  end

  defp release_attached(state), do: %{state | attached: nil}

  defp release_held_lines(%{attached: %{session: session}} = state) do
    state.held_lines |> :queue.to_list() |> Enum.each(&send_control(session, &1))
    %{state | held_lines: :queue.new(), held_count: 0}
  end

  # Audio the phone was sent and never reported, or that still waits here, is
  # unheard: on Grok it is interrupted now, cut at what was heard, since the
  # session ends a call whose audio stays unreported for 2 s.
  defp detach(state) do
    token = make_ref()
    timer = Process.send_after(self(), {:window_expired, token}, state.window_ms)
    :ok = trace_gap(state, &LiveTelemetry.phone_detached/1)

    state = %{
      cancel_link_watch(state)
      | attached: nil,
        window: %{token: token, timer: timer},
        detached_at: state.clock.()
    }

    state = let_frame_go(state)
    if CallAudio.unheard?(state.audio), do: interrupt_unheard(state), else: state
  end

  # A session that went quiet while the phone held audio to report on is a
  # link that died without closing (a relay stream left half open): the call
  # lets it go as a `:DOWN` would, and tells it to close, so a phone whose
  # link is in fact alive reconnects and resumes rather than talking on to a
  # call that no longer hears it. A computer's session also carries its chat
  # and its settings, so there the call alone ends, as a link too slow for a
  # call (M97 D20); pumping happens inside handlers that go on, so the end is
  # a message to self.
  defp quiet_detach(%{endpoint: {:computer, _id}} = state, quiet_ms) do
    Logger.info(
      "voice: #{who(state)}'s session was silent #{quiet_ms} ms mid-call; the call ends " <>
        "and the session stays up"
    )

    link_too_slow(cancel_link_watch(state))
  end

  defp quiet_detach(%{attached: %{session: session}} = state, quiet_ms) do
    Logger.info(
      "voice: #{who(state)}'s session was silent #{quiet_ms} ms mid-call; " <>
        "its call waits to resume"
    )

    send(session, {:mobile_call_silent, self()})
    state |> release_attached() |> detach()
  end

  # Watched only while the phone holds audio it reports on: listening or
  # muted, it has nothing to say.
  defp watch_link(%{attached: %{}, link_watch: nil} = state) do
    if CallAudio.outstanding_ms(state.audio) > 0,
      do: arm_link_watch(%{state | heard_at: state.clock.()}, state.quiet_ms),
      else: state
  end

  defp watch_link(%{link_watch: %{}} = state) do
    if CallAudio.outstanding_ms(state.audio) > 0, do: state, else: cancel_link_watch(state)
  end

  defp watch_link(state), do: state

  defp link_quiet(state) do
    quiet = state.clock.() - state.heard_at

    cond do
      CallAudio.outstanding_ms(state.audio) == 0 -> state
      quiet >= state.quiet_ms -> quiet_detach(state, quiet)
      true -> arm_link_watch(state, state.quiet_ms - quiet)
    end
  end

  defp arm_link_watch(state, after_ms) do
    token = make_ref()
    timer = Process.send_after(self(), {:link_quiet, token}, after_ms)
    %{state | link_watch: %{token: token, timer: timer}}
  end

  defp cancel_link_watch(%{link_watch: %{timer: timer}} = state) do
    _left = Process.cancel_timer(timer)
    %{state | link_watch: nil}
  end

  defp cancel_link_watch(state), do: state

  defp report_resume(%{detached_at: at} = state) when is_integer(at) do
    gap_ms = max(state.clock.() - at, 0)
    Logger.info("voice: #{who(state)}'s call resumed after #{gap_ms} ms away")
    trace_gap(state, &LiveTelemetry.phone_resumed(&1, gap_ms))
  end

  defp report_resume(_state), do: :ok

  # A phone's gap goes on the voice session's trace, which its `call_ready`
  # named; a call whose session has not started has none, and the log line is
  # the record.
  defp trace_gap(%{trace: nil}, _emit), do: :ok

  defp trace_gap(state, emit) do
    emit.(%{
      session_id: state.trace.session_id,
      call_uuid: state.trace.call_uuid,
      engine: state.config.engine,
      provider: state.config.provider,
      model: state.config.model,
      voice: state.config.voice,
      endpoint: Endpoint.format(state.endpoint)
    })
  end

  defp cancel_window(%{window: %{timer: timer}} = state) do
    _remaining = Process.cancel_timer(timer)
    %{state | window: nil}
  end

  defp cancel_window(state), do: state

  defp attached_session?(%{attached: %{session: session}}, session), do: true
  defp attached_session?(_state, _session), do: false

  defp down(ref, _reason, %{attached: %{ref: ref}} = state) do
    Logger.info("voice: #{who(state)}'s session closed; its call waits to resume")
    {:noreply, detach(state)}
  end

  # A session that died, or one that ended the call on the owner's goodbye
  # (its `call_ended` already relayed, M96 §6.2): either way the call is over.
  defp down(ref, reason, %{client: %CallClient{session_ref: ref} = client} = state) do
    {_ending, client} = CallClient.session_down(client, reason)
    state = drain_emitted(%{state | client: client}, @max_emitted)
    close(state, "ended")
  end

  defp down(_ref, _reason, state), do: {:noreply, state}

  # -- the phone's frames ---------------------------------------------------------------

  defp phone_frame("call_line", header, bytes, _at, state) do
    case Map.get(header, "control_seq") do
      seq when is_integer(seq) and seq <= state.control_seq -> {:noreply, state}
      seq -> state |> put_control_seq(seq) |> phone_line(bytes)
    end
  end

  defp phone_frame("call_audio", _header, pcm, at, state) do
    cond do
      state.clock.() - at >= CallAudio.max_age_ms() ->
        {:noreply, state}

      match?(%CallClient{session: session} when is_pid(session), state.client) ->
        audio_up(pcm, state)

      true ->
        {:noreply, state}
    end
  end

  defp phone_frame("call_frame", _header, jpeg, at, %{client: %CallClient{}} = state) do
    case run_client(state, &CallClient.frame(&1, :camera, jpeg, at)) do
      {:cont, state} -> {:noreply, state}
      {:stop, state} -> end_on_error(state)
    end
  end

  # No camera can be on before the handshake.
  defp phone_frame("call_frame", _header, _jpeg, _at, state) do
    Logger.info("voice: #{who(state)}'s call dropped a camera frame before its handshake")
    {:noreply, state}
  end

  defp put_control_seq(state, seq) when is_integer(seq), do: %{state | control_seq: seq}
  defp put_control_seq(state, nil), do: state

  defp audio_up(pcm, state) do
    case run_client(state, &CallClient.audio(&1, pcm)) do
      {:cont, state} -> {:noreply, state}
      {:stop, state} -> end_on_error(state)
    end
  end

  # Only a camera frame is counted, once the call has its client: any other
  # frame from a session that is not the call's is dropped as it always was.
  defp stray_frame("call_frame", %{client: %CallClient{} = client} = state),
    do: %{state | client: CallClient.drop_frame(client, :camera, :not_attached)}

  defp stray_frame(_type, state), do: state

  # A detach lets the session's frame go, and the picture it was, so the
  # phone's first frame after a resume is taken whatever it shows. The match
  # holds because `SessionControl.frame/2` is a cast, which answers `:ok`
  # whatever the session's state, so `CallClient.let_frame_go/1` cannot stop
  # while the session is a pid; a verb that could would need its `{:stop, _}`
  # handled here.
  defp let_frame_go(%{client: %CallClient{session: session}} = state) when is_pid(session) do
    {:cont, state} = run_client(state, &CallClient.let_frame_go/1)
    state
  end

  defp let_frame_go(state), do: state

  defp camera_on?(%{client: %CallClient{sharing: :camera}}), do: true
  defp camera_on?(_state), do: false

  defp phone_line(state, bytes) do
    case Protocol.decode_client_event(bytes, state.config) do
      {:ok, event} -> line(event, state)
      {:error, reason} -> refuse_line(reason, state)
    end
  end

  defp line(
         %{type: "client_hello", payload: %{"protocol_version" => version} = hello},
         %{client: nil} = state
       ) do
    case Protocol.hello_reply(version) do
      {:ok, reply} -> {:noreply, state |> send_line(reply) |> new_client(version, hello)}
      {:error, refusal} -> state |> send_line(refusal) |> close("ended")
    end
  end

  # A link can drop with the handshake in flight, so the phone sends it again
  # on resume when it never saw `server_hello`: the negotiated version again is
  # answered again; any other is refused.
  defp line(
         %{type: "client_hello", payload: %{"protocol_version" => version}},
         %{client: %CallClient{protocol_version: version}} = state
       ) do
    {:ok, reply} = Protocol.hello_reply(version)
    {:noreply, send_line(state, reply)}
  end

  defp line(%{type: "client_hello"}, state), do: refuse_line(:unexpected_client_hello, state)
  defp line(_event, %{client: nil} = state), do: refuse_line(:handshake_required, state)
  defp line(%{type: "audio_chunk"}, state), do: refuse_line(:audio_on_call_line, state)

  # Credit on every engine, checked as the session checks it; on to the
  # session only on Grok, whose ids these are.
  defp line(%{type: "playback_progress", payload: payload} = event, state) do
    %{"playback_id" => id, "played_ms" => played, "drained" => drained?} = payload

    case CallAudio.progress(state.audio, id, played, drained?) do
      {:ok, audio} -> forward_progress(event, pump(%{state | audio: audio}))
      {:error, reason} -> refuse_line(reason, state)
    end
  end

  defp line(%{type: "mute", payload: payload} = event, state) do
    case run_client(state, &CallClient.event(&1, event)) do
      {:cont, state} -> {:noreply, %{state | muted?: Map.get(payload, "enabled", true) == true}}
      {:stop, state} -> end_on_error(state)
    end
  end

  defp line(%{type: "call_stop"} = event, state) do
    {_verdict, state} = run_client(state, &CallClient.event(&1, event))
    close(state, "ended")
  end

  defp line(event, state), do: client_event(event, state)

  defp forward_progress(event, %{config: %{engine: "xai_realtime"}} = state),
    do: client_event(event, state)

  defp forward_progress(_event, state), do: {:noreply, state}

  defp client_event(event, state) do
    case run_client(state, &CallClient.event(&1, event)) do
      {:cont, state} -> {:noreply, state}
      {:stop, state} -> end_on_error(state)
    end
  end

  defp refuse_line(reason, state) do
    state |> send_line(CallClient.error_frame(reason)) |> end_on_error()
  end

  defp new_client(state, version, hello) do
    call = self()

    client =
      state.client_opts
      |> Keyword.merge(
        endpoint: state.endpoint,
        protocol_version: version,
        config: state.config,
        emit: fn event ->
          send(call, {:call_emitted, event})
          :ok
        end,
        task_supervisor: state.task_supervisor,
        deadline_ms: state.deadline_ms,
        camera?: Map.fetch!(hello, "camera"),
        screen?: Map.fetch!(hello, "screen")
      )
      |> CallClient.new()

    %{state | client: client}
  end

  # A verb runs here, in the call's own process; what it emitted, and what the
  # session queued that it flushed, is read back in order before anything else.
  defp run_client(state, verb) do
    {verdict, client} = verb.(state.client)
    {verdict, drain_emitted(%{state | client: client}, @max_emitted)}
  end

  defp drain_emitted(state, 0), do: state

  defp drain_emitted(state, remaining) do
    receive do
      {:call_emitted, event} ->
        state |> deliver_server_event(event) |> drain_emitted(remaining - 1)
    after
      0 -> state
    end
  end

  # -- the session's frames, on their way down ---------------------------------------------

  defp deliver_server_event(state, %{type: "audio_delta", audio: audio} = event) do
    with {:ok, pcm} <- Base.decode64(audio),
         {:ok, queued} <-
           CallAudio.put(state.audio, playback_id(state, event), pcm, state.clock.()) do
      pump(%{state | audio: queued})
    else
      _invalid ->
        Logger.warning("voice: #{who(state)}'s call dropped audio that was not PCM16")
        state
    end
  end

  defp deliver_server_event(state, %{type: "call_ready", call_id: id} = event) do
    %{state | trace: %{session_id: id, call_uuid: Map.get(event, :call_uuid)}}
    |> send_line(event)
  end

  # The stop goes as `:stop`, so the session drops the audio queued before it.
  defp deliver_server_event(state, %{type: "playback_stop"} = event) do
    %{state | audio: CallAudio.clear(state.audio), minted: state.minted + 1}
    |> send_line(event, :stop)
  end

  defp deliver_server_event(state, %{type: "task", delegation_id: id, status: status} = event) do
    %{state | delegations: Map.put(state.delegations, id, status)} |> send_line(event)
  end

  defp deliver_server_event(state, event), do: send_line(state, event)

  defp playback_id(_state, %{playback_id: id}) when is_binary(id), do: id
  defp playback_id(state, _event), do: "m#{state.minted}"

  defp send_line(state, event, class \\ :control) do
    case encode_line(event) do
      {:ok, json} -> control(state, line_event(state.call_id, json), class)
      {:error, reason} -> unsent_line(state, event, reason)
    end
  end

  defp unsent_line(state, event, reason) do
    Logger.error(
      "voice: #{who(state)}'s call could not carry a #{inspect(event[:type])} " <>
        "frame: #{inspect(reason)}"
    )

    state
  end

  defp encode_line(%{type: type} = event) do
    with {:ok, line} <- Protocol.encode_server_event(type, Map.delete(event, :type)) do
      {:ok, String.trim_trailing(line, "\n")}
    end
  end

  # A line held while the phone is away goes as a control when it comes back:
  # the session it comes back on has no audio of the call's queued before it.
  defp control(state, event, class \\ :control)

  defp control(%{attached: %{session: session}} = state, event, class) do
    send(session, {:mobile_call, self(), class, event})
    state
  end

  defp control(state, event, _class) do
    held = :queue.in(event, state.held_lines)

    if state.held_count < @max_held_lines,
      do: %{state | held_lines: held, held_count: state.held_count + 1},
      else: %{state | held_lines: elem(:queue.out(held), 1)}
  end

  defp pump(state) do
    now = state.clock.()
    {audio, frames, dropped} = CallAudio.take(state.audio, now, state.attached != nil)
    state = watch_link(%{state | audio: audio})
    Enum.each(frames, &send_audio(state, &1))

    cond do
      CallAudio.too_slow?(audio, now) -> link_too_slow(state)
      dropped > 0 and state.attached == nil -> interrupt_unheard(state)
      true -> state
    end
  end

  defp send_audio(%{attached: %{session: session}} = state, {playback_id, pcm}) do
    send(
      session,
      {:mobile_call, self(), :audio,
       %{
         "t" => "call_audio",
         "call_id" => state.call_id,
         "playback_id" => playback_id,
         "bytes" => pcm
       }}
    )
  end

  # Grok paces its audio by the phone's reports and ends a call whose audio
  # goes unacknowledged for 2 s; audio a detached phone never heard (in flight
  # when it went, or aged out while it was away) is interrupted, once a
  # detach, cut at what was heard.
  defp interrupt_unheard(%{detach_interrupted?: false, config: %{engine: "xai_realtime"}} = state) do
    {_verdict, state} =
      run_client(%{state | detach_interrupted?: true}, &CallClient.interrupt(&1, nil))

    state
  end

  defp interrupt_unheard(state), do: state

  # The link is too slow for a call: it ends, the session stays up. Pumping
  # happens inside handlers that go on, so the end is a message to self.
  defp link_too_slow(state) do
    send(self(), {:call_end_now, "link_too_slow"})
    state
  end

  # -- ending ------------------------------------------------------------------------------------

  defp close_from(session, call_id, %{call_id: call_id} = state) do
    if state.attached == nil or attached_session?(state, session) do
      state = %{release_attached(state) | attached: %{session: session, ref: nil}}
      close(stop_session(state), "ended")
    else
      {:noreply, state}
    end
  end

  defp close_from(session, call_id, state) do
    send_control(session, close_event(call_id, "unknown_call"))
    {:noreply, state}
  end

  defp revoke(state) do
    Logger.info("voice: #{who(state)} was removed; its call ends")

    state
    |> send_line(CallClient.error_frame("revoked"))
    |> mute_for_good()
    |> cancel_unsettled()
    |> stop_and_close("revoked")
  end

  defp mute_for_good(%{client: %CallClient{session: session}} = state) when is_pid(session) do
    {_verdict, state} = run_client(state, &CallClient.mute(&1, true))
    state
  end

  defp mute_for_good(state), do: state

  # Waiting ones first: cancelling the running one starts the one behind it.
  defp cancel_unsettled(%{client: %CallClient{session: session}} = state) when is_pid(session) do
    {pending, running} =
      state.delegations
      |> Enum.filter(fn {_id, status} -> status in @task_unsettled end)
      |> Enum.split_with(fn {_id, status} -> status == "pending" end)

    Enum.reduce(pending ++ running, state, fn {id, _status}, state ->
      {_verdict, state} = run_client(state, &CallClient.task_cancel(&1, id))
      state
    end)
  end

  defp cancel_unsettled(state), do: state

  # Why a too-slow link ended the call goes first, as the Realtime error the
  # session's own frames cannot say, ahead of the session's last frames
  # (revocation does the same, `revoke/1`).
  defp finish(state, "link_too_slow" = ending) do
    state |> send_line(CallClient.error_frame(ending)) |> stop_and_close(ending)
  end

  defp finish(state, ending), do: stop_and_close(state, ending)

  defp stop_and_close(state, ending), do: state |> stop_session() |> close(ending)

  defp end_on_error(state) do
    state = %{state | client: state.client && CallClient.teardown(state.client)}
    close(state, "ended")
  end

  defp stop_session(%{client: %CallClient{session: session}} = state) when is_pid(session) do
    {_verdict, state} = run_client(state, &CallClient.call_stop/1)
    state
  end

  defp stop_session(state), do: state

  defp close(state, ending) do
    :ok = give_up_name(state)
    _state = control(state, close_event(state.call_id, ending))
    :ok = hand_on(state)
    {:stop, :normal, state}
  end

  # A call gives up its device's name before it tells the device it closed,
  # so a `call_open` sent on the close starts a new call instead of reaching
  # this one on its way out. Its session has been stopped by then
  # (`stop_session/1`).
  defp give_up_name(state), do: Registry.unregister(state.calls, state.device_id)

  # A device that did not wait for the close, because the app's bridge died
  # and its next one called at once, opened its next call while this one was
  # stopping its session. That open and the frames sent after it are waiting
  # here: with the name given up, they go where the device meant them to, a
  # new call, as old as they are. A word that ends the device's call
  # (`notify/3`), the one that ended this call too, goes on after them,
  # whichever came first, for it ends any call they open. At most what is
  # waiting now is handed on.
  defp hand_on(%{calls: calls, device_id: device_id} = state) do
    {:message_queue_len, waiting} = Process.info(self(), :message_queue_len)
    words = hand_on(state, waiting, List.wrap(state.last_word))
    Enum.each(words, &notify(calls, device_id, &1))
  end

  defp hand_on(_state, 0, words), do: words

  defp hand_on(%{calls: calls, device_id: device_id} = state, left, words) do
    receive do
      {:call_open, session, call_id, resume?} ->
        opened = open(state.endpoint, session, call_id, resume?, state.start_opts)
        :ok = answered(opened, session, call_id)
        hand_on(state, left - 1, words)

      {:call_frame, session, _type, %{"call_id" => call_id}, _bytes, _at} = frame ->
        :ok = answered(pass(calls, device_id, frame), session, call_id)
        hand_on(state, left - 1, words)

      {kind, _why} = word when kind in [:mobile_revoked, :call_end] ->
        hand_on(state, left - 1, [word | words])
    after
      0 -> words
    end
  end

  defp answered(:ok, _session, _call_id), do: :ok

  defp answered({:close, ending}, session, call_id),
    do: send_control(session, close_event(call_id, ending))

  defp line_event(call_id, json) when is_binary(json),
    do: %{"t" => "call_line", "call_id" => call_id, "bytes" => json}

  defp line_event(call_id, frame) when is_map(frame) do
    {:ok, json} = encode_line(frame)
    line_event(call_id, json)
  end

  defp close_event(call_id, ending),
    do: %{"t" => "call_close", "call_id" => call_id, "reason" => ending}

  defp send_control(session, event) do
    send(session, {:mobile_call, self(), :control, event})
    :ok
  end

  defp voice_running?(guard), do: not is_nil(GenServer.whereis(guard))

  # Who the call is for, as the lease and the trace name it.
  defp who(state), do: Endpoint.format(state.endpoint)

  defp monotonic_ms, do: System.monotonic_time(:millisecond)
end
