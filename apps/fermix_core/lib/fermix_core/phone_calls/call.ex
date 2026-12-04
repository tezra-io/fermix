defmodule FermixCore.PhoneCalls.Call do
  @moduledoc """
  The per-call worker (M94 §04, §08, §09, §10): the one process that dials a
  phone call, attaches to it, observes it, controls it and ends it, and then
  sends `PhoneCalls.Manager` the call's one end report. It meets the
  Manager's worker contract (`PhoneCalls.Manager`'s moduledoc): started
  `:temporary` with the Manager's args, `cancel/2` asynchronous,
  `prompt_version/1` the telephone instructions' version.

  This module is the process: thin callbacks over what the call does next.
  What is one concept of its own lives beside it, pure or nearly so:
  `Call.Delegations` (the backend turns' slots and handles), `Call.Keypad`
  (one key at a time), `Call.Ending` (what ends a call, the words each end
  writes, and its stages), `Call.EndReport` (the one report), `Call.Timers`
  and `Call.Tasks` (its timers and its linked tasks) and `Call.Printable`
  (what its status prints). The controls a backend turn uses reach it
  through `PhoneCalls.CallControls`. Every bound it enforces is
  `PhoneCalls.Limits`'. It reaches its engine only through
  `PhoneCalls.CallTransport`, by the transport its row's profile names
  (`CarrierProfile`), and names no engine of its own.

  Its callbacks never wait: the create request (which can wait up to a minute
  for its answer), each hangup request, the outcome extraction and each stop
  of a backend turn (`Delegate.cancel/2`, which in production waits on the
  gateway queue) run in linked tasks whose results arrive as messages, and
  every timer is delivered as a message. So it answers a cancel, a keypad
  press or a finish at every moment, and nothing on its way to a hangup calls
  into another application. Its only blocking calls are the ledger's, each
  bounded (`{:error, :timeout}`), and the connection's local frame sends.

  ## States

    * `dispatching` (its `handle_continue`): readiness is asked again
      (`PhoneCalls.Readiness`, the one decision admission and the settings
      status use), on the row's profile, over the section read once for the
      dispatch and the backend this worker was handed; then the credentials
      are resolved, the
      prompt rendered, and `Ledger.claim_dispatch/4` written. Any refusal
      ends here as `failed` with nothing dialed, what is missing in
      Readiness's own words. On the claim, exactly ONE create request starts,
      in a task.
    * `creating`: the create is in flight. It cannot be retracted, so a
      cancel here is only remembered. Rejected or provably not sent →
      `failed`, in the vendor's words; its answer lost or no answer by
      `Limits.max_create_wait_ms/0` → `dispatch_unknown`. Nothing is ever
      sent again. A session id is recorded (`record_session/4`, with the
      carrier's own id for the call when the transport gave one) before
      anything else; with a cancel remembered, the session is only closed
      (hung up), never attached.
    * `attaching`: the call's connection is started at once, bounded by the
      transport's attach deadline. The row's persisted ringing and call
      deadlines are armed. A late or failed attach ends the call.
    * `live`: events are reduced forward only. Ringing is optional;
      `answered`, or the recipient heard when `answered` was missed, make
      the call active (which never means a person answered), stop the
      ringing timer and start the recipient-silence timer. The recipient is
      heard by their first words, or by their speech starting on a transport
      that reports it (`remote_speech_started`, which carries no words), one
      rule for both (`heard/2`). The opening line waits
      `Limits.opening_wait_ms/0` for the recipient to speak first: heard
      before it (or a call made active by them), it is never sent, the voice
      answering them from its instructions; unheard, it is sent once. Transcript fragments are kept in arrival order, in bounded
      memory (`Limits.max_transcript_bytes/0`), never logged. Delegations run
      one scoped backend turn each through the `PhoneCalls.Delegate` the
      start args name; the keypad and the finish request come from that turn.
      A finish begins the ending at once, and so does the voice's own
      (`finish` from the transport, on an engine whose voice ends a call).
    * `ending`, from any end (`Call.Ending`'s causes): backend work is
      stopped first; a reply still being spoken gets a bounded wait; the row
      advances to `closing`; then hangup requests, none once the session
      closed, each counted first (`consume(:cleanup_attempts)`): one that
      did not end the call or prove it over (`CallTransport.hangup_again?/1`)
      is followed, once it has answered or its wait ran out, by another,
      spaced, inside `Limits.cleanup_window_ms/0`, up to the session's
      `Limits.max_hangup_requests/0`, its Manager's included; an accepted one
      is not repeated. Then the connection is kept for
      `Limits.terminal_drain_ms/0` to receive the session's close, which is
      written the moment it arrives (`Ledger.record_closure/3`), so a
      confirmed end survives the worker; past it, the connection is closed
      all the same.
    * `finalizing`: the connection is closed and the one outcome extraction
      runs, bounded by its own timeout and `Limits.result_extraction_grace_ms/0`
      more. Then the one end report goes to the Manager and the worker exits
      normally.

  The engine's stop (`cancel(pid, :shutdown)`) shortens every state, the
  ending tail included: no wait for speech, the stop's own hangup wait for a
  hangup still outstanding, no outcome read (one in flight is abandoned), and
  the report at once. An owner's stop or the off switch in the tail changes
  nothing.

  One place decides whether the call's result was read (`reading/2`). It was
  not when the worker never got a reading (the engine stopped, the transcript
  reached its bound, the reading ran out of time or crashed: `unknown` with
  `Outcome.unread_report/1`'s code) or when the reader itself failed (its
  outcome's `extraction` is `{:failed, class, detail}`, its class kept as
  the reason). Either way the report carries the call's last words as its
  evidence (`Call.LastWords`): the transcript ends with the worker, and these
  lines tell the owner whether anything was agreed.

  A backend turn that ends the call (`finish`, "hang up once the
  conversation is over") ends it when the finish is taken, for every reason:
  the turn that asked is retired, and its reply, if one still comes, is never
  said (commentary is spoken aloud, and a turn's summary is meant for nobody
  on the line). The hangup still waits, bounded, for the voice's own speech
  to go quiet, so its goodbye is not cut; on `:voicemail` it does not wait.
  That turn is not stopped: it is inside its own `phone_call_end` call, and a
  stop would race that call and could kill it before its one tool event. It
  ends by itself, within its own bounds (its steps, the bridge's deadline),
  and at the latest when this worker has gone (the bridge stops a turn whose
  worker is down); every control it presents meanwhile is refused (its handle
  is retired, then the call is unknown), and its late answer is ignored or
  reaches no one. Every other running turn is stopped. A turn retired at the
  end counts as a backend turn whose usage is unknown, as a turn past its
  time does.

  The voice can end the call itself, on an engine that lets it (the
  transport's `finish` event, for one of the reasons a backend turn's finish
  takes and with no note). It is taken as a backend turn's finish is, while
  the call is live and not already ending, with no finishing turn, so every
  running turn is stopped; and the hangup does not wait for speech to go
  quiet, since the transport sends it only once what the voice said last
  has been played. A `finish` with any other reason is malformed: logged,
  never acted on.

  ## Start args and seams

  The Manager's args (its worker contract), merged over what the composition
  root hands every worker (`FermixCore.Application.phone_calls_opts/0`):
  `:transport_opts` (the transport's wiring) and `:delegate` (the backend a
  call's turns run on; `nil` when none is configured, which Readiness
  refuses, so such a call dials nothing). The rest are production values
  unless a test names its own: `:transport` (the transport the row's profile
  names, `CarrierProfile.fetch!/1` of its `carrier_profile`),
  `:readiness` (`&Readiness.current/1`, handed `:config`, the row's
  `:profile`, `:call_backend?` and this worker's own `:transport_opts`, the
  world the call runs in), `:outcome` (`PhoneCalls.Outcome`),
  `:prompt` (`PhoneCalls.Prompt`), `:config` (`&PhoneCalls.Config.get/0`),
  `:credentials` (`PhoneCalls.Config.credentials/2`, handed the section and
  the row's profile), `:ledger` (`PhoneCalls.Ledger`),
  `:schedule` (`Process.send_after/3` to itself), `:monotonic`
  (milliseconds) and `:registry` (`CallControls.registry_name/0`).
  """

  use GenServer

  require Logger

  alias FermixCore.PhoneCalls.Brief
  alias FermixCore.PhoneCalls.Call.Delegations
  alias FermixCore.PhoneCalls.Call.Ending
  alias FermixCore.PhoneCalls.Call.EndReport
  alias FermixCore.PhoneCalls.Call.Keypad
  alias FermixCore.PhoneCalls.Call.LastWords
  alias FermixCore.PhoneCalls.Call.Printable
  alias FermixCore.PhoneCalls.Call.Tasks
  alias FermixCore.PhoneCalls.Call.Timers
  alias FermixCore.PhoneCalls.CallControls
  alias FermixCore.PhoneCalls.CallTransport
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Config
  alias FermixCore.PhoneCalls.Delegate
  alias FermixCore.PhoneCalls.Ledger
  alias FermixCore.PhoneCalls.Limits
  alias FermixCore.PhoneCalls.Manager
  alias FermixCore.PhoneCalls.Outcome
  alias FermixCore.PhoneCalls.Prompt
  alias FermixCore.PhoneCalls.Readiness

  # A turn's handle: random bytes, never a bound.
  @handle_bytes 18

  @finish_reasons CallControls.finish_reasons()

  # What the voice is given to say when a backend turn cannot answer. Each is
  # a sentence the person called may hear: never the engine's own words.
  @busy_line "Please bear with me; I am still on your earlier request."
  @turns_spent_line "I can't look into anything more during this call; the owner will " <>
                      "follow up. Thank you for your time."
  @failed_line "I can't get that done during this call; the owner will follow up on it."
  @timeout_line "That is taking too long; the owner will follow up on it."

  # Inspected anywhere (a crash's stack frame, which carries its arguments
  # past `format_status/1`; `:sys.get_state/1`), the state prints only these
  # fields: never the call's words, a handle or a seam.
  @derive {Inspect,
           only: [
             :call_id,
             :session_id,
             :phase,
             :dispatch,
             :provider_session,
             :progress,
             :answered?,
             :attached?,
             :transcript_bytes,
             :transcript_full?,
             :usage_seconds,
             :engine_stop?,
             :cancel,
             :ending
           ]}
  defstruct [
    :call_id,
    :row,
    :brief,
    :manager,
    :repo,
    :now_fn,
    :session_id,
    :parent_session,
    :registry,
    :profile,
    :transport,
    :transport_opts,
    :delegate,
    :readiness,
    :ledger,
    :outcome,
    :prompt,
    :config,
    :credentials,
    :monotonic,
    :timers,
    :tasks,
    phase: :dispatching,
    dispatch: :none,
    provider_session: nil,
    connection: nil,
    attached?: false,
    progress: :none,
    answered?: false,
    opening: nil,
    opening_sent?: false,
    recipient_spoke?: false,
    transcript: [],
    transcript_bytes: 0,
    transcript_full?: false,
    last_assistant_ms: nil,
    usage_seconds: nil,
    closed: nil,
    call_failed: nil,
    vendor_error: nil,
    hangup_error: nil,
    hangup_started_ms: nil,
    delegations: Delegations.new(),
    backend: %{totals: %{}, turns: 0, unmeasured: 0},
    ledger_logged: MapSet.new(),
    keypad: nil,
    finish: nil,
    finishing_turn: nil,
    cancel: nil,
    engine_stop?: false,
    ending: nil
  ]

  # --- public API ---------------------------------------------------------------

  @doc "Starts the worker with its start args (see the moduledoc)."
  @spec start_link(map()) :: GenServer.on_start()
  def start_link(%{call_id: call_id} = args) when is_binary(call_id),
    do: GenServer.start_link(__MODULE__, args)

  @doc """
  The Manager's stop: `:owner`, `:disabled`, or `:shutdown` (the engine's
  orderly stop, `PhoneCalls.Manager.drain/1`). Asynchronous. Before the
  dispatch claim nothing is dialed; a create in flight is waited for and its
  session, if any, only closed; a live call stops its backend work and ends.
  The engine's stop hangs up at once, with no wait for a reply still being
  spoken, waits for its hangup requests only `Limits.shutdown_hangup_wait_ms/0`
  in all, and reads no outcome, all to fit the engine's stop: the call reports that
  Fermix stopped (`engine_stopped`), outcome `unknown`.
  """
  @spec cancel(pid(), :owner | :disabled | :shutdown) :: :ok
  def cancel(pid, why) when is_pid(pid) and why in [:owner, :disabled, :shutdown],
    do: GenServer.cast(pid, {:cancel, why})

  @doc "The version of the telephone instructions a call of `profile` runs on."
  @spec prompt_version(CarrierProfile.t()) :: String.t()
  def prompt_version(%CarrierProfile{} = profile), do: Prompt.version(profile)

  # --- GenServer ------------------------------------------------------------------

  @impl true
  def init(args) do
    Process.flag(:trap_exit, true)
    state = build_state(args)

    case Registry.register(state.registry, state.call_id, nil) do
      {:ok, _owner} -> {:ok, state, {:continue, :dispatch}}
      {:error, reason} -> {:stop, {:not_registered, reason}}
    end
  end

  @impl true
  def handle_continue(:dispatch, state), do: state |> dispatch() |> noreply()

  @impl true
  def handle_cast({:cancel, why}, state), do: state |> cancel_call(why) |> noreply()
  def handle_cast(_other, state), do: noreply(state)

  @impl true
  def handle_call({:press_keys, handle, keys}, from, state) do
    case press(state, from, handle, keys) do
      {:deferred, state} -> noreply(state)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:finish, handle, reason, note}, _from, state) do
    case finish_request(state, handle, reason, note) do
      {:ok, %{phase: :reported} = state} -> {:stop, :normal, :ok, state}
      {:ok, state} -> {:reply, :ok, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(_other, _from, state), do: {:reply, {:error, :unknown_request}, state}

  @doc """
  The worker's status as a crash report or `:sys.get_status/1` prints it
  (`Call.Printable`): the state and the message in hand without the call's
  words, and a crash reason's stack frames by arity.
  """
  @impl true
  def format_status(status) when is_map(status) do
    status
    |> Map.replace_lazy(:state, &Printable.state/1)
    |> Map.replace_lazy(:message, &Printable.message/1)
    |> Map.replace_lazy(:reason, &Printable.reason/1)
  end

  @impl true
  def handle_info({:phone_call_transport, pid, payload}, %{connection: pid} = state)
      when is_pid(pid),
      do: state |> connection(payload) |> noreply()

  def handle_info({:phone_call_transport, _stopped, _payload}, state), do: noreply(state)

  def handle_info({:phone_call_timer, kind, token}, state),
    do: state |> timer(kind, token) |> noreply()

  def handle_info({:phone_call_delegation, call_id, id, result}, state),
    do: state |> delegation_result(call_id, id, result) |> noreply()

  def handle_info({ref, result}, state) when is_reference(ref),
    do: state |> task_message(ref, {:result, result}) |> noreply()

  def handle_info({:DOWN, ref, :process, _pid, reason}, state),
    do: state |> task_message(ref, {:down, reason}) |> noreply()

  def handle_info({:EXIT, pid, reason}, %{connection: pid} = state) when is_pid(pid),
    do: state |> connection_closed({:exited, reason}) |> noreply()

  def handle_info({:EXIT, _pid, _reason}, state), do: noreply(state)
  def handle_info(_other, state), do: noreply(state)

  defp noreply(%{phase: :reported} = state), do: {:stop, :normal, state}
  defp noreply(state), do: {:noreply, state}

  # --- dispatching ------------------------------------------------------------------

  defp dispatch(state) do
    config = state.config.()
    backend? = match?({:ok, _module}, Delegate.checked(state.delegate))

    readiness =
      state.readiness.(
        config: config,
        profile: state.profile,
        call_backend?: backend?,
        transport_opts: state.transport_opts
      )

    with :ok <- ready(readiness),
         {:ok, creds} <- state.credentials.(config, state.profile),
         {:ok, rendered} <- state.prompt.render(state.brief, state.profile, now: now(state)),
         {:ok, row} <- claim_dispatch(state) do
      start_create(
        %{state | row: row, opening: rendered.opening},
        create_request(state, creds, rendered)
      )
    else
      {:error, reason} -> report(state, :none, undispatched(reason))
    end
  end

  # The decision admission made, made again before anything is sent, on the
  # row's own profile: a setting changed since is caught here, in Readiness's
  # own words, and a change of engine never moves this call to another.
  defp ready(:ready), do: :ok
  defp ready(:disabled), do: {:error, :phone_calls_disabled}
  defp ready({:needs_setup, [_ | _] = reasons}), do: {:error, {:needs_setup, reasons}}

  defp undispatched({:needs_setup, reasons}), do: Enum.map_join(reasons, "; ", &to_string/1)
  # The claim's store did not answer: whether it wrote is unknown, and nothing
  # was sent, so nothing was dialed.
  defp undispatched(:timeout), do: "dispatch_claim_timeout"
  defp undispatched(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp undispatched({:prompt_too_large, part, _bytes, _max}), do: "prompt_too_large: #{part}"
  defp undispatched({:not_admitted, status}), do: "dispatch_claim_refused: #{status}"
  defp undispatched(reason), do: "dispatch_claim_failed: " <> describe(reason)

  defp claim_dispatch(state),
    do: state.ledger.claim_dispatch(state.call_id, state.profile, now(state), server: state.repo)

  # The seam's request (`t:PhoneCalls.CallTransport.create_request/0`): the
  # transport makes its engine's own of it.
  defp create_request(state, creds, rendered) do
    %{
      api_key: creds.api_key,
      model: state.row.model,
      voice: state.row.voice,
      instructions: rendered.instructions,
      context: rendered.context,
      destination: state.brief.destination,
      caller_number: state.brief.caller_number,
      sip_username: creds.sip_username,
      sip_password: creds.sip_password,
      session_id: state.session_id,
      parent_session: state.parent_session
    }
  end

  # The one create. The request, credentials included, lives only in the task.
  defp start_create(state, request) do
    %{transport: transport, transport_opts: opts} = state

    %{state | phase: :creating}
    |> start_task(:create, fn -> transport.create_session(request, opts) end)
    |> arm(:create_watchdog, Limits.max_create_wait_ms())
  end

  defp created(state, {:ok, %{session_id: session_id} = created}) when is_binary(session_id),
    do: session_created(state, session_id, Map.get(created, :carrier_call_id))

  defp created(state, {:error, {:rejected, status, vendor}}),
    do: report(state, :rejected, "create_rejected" <> http_status(status), vendor_words(vendor))

  defp created(state, {:error, {:not_sent, reason}}),
    do: report(state, :not_sent, "create_not_sent: " <> describe(reason))

  defp created(state, {:error, {:unknown, reason}}),
    do: report(state, :unknown, "create_unknown: " <> describe(reason))

  defp created(state, other),
    do: report(state, :unknown, "create_unknown: " <> describe({:unexpected, other}))

  defp session_created(state, session_id, carrier_call_id) do
    state = %{state | dispatch: :created, provider_session: session_id, progress: :connecting}
    opts = carrier_call(carrier_call_id, server: state.repo)

    # A refusal and a store that did not answer alike: the session is hung up
    # by the id in hand and never attached.
    case state.ledger.record_session(state.call_id, session_id, now(state), opts) do
      {:ok, row} -> after_session(%{state | row: row})
      {:error, reason} -> session_not_recorded(state, reason)
    end
  end

  # The carrier's own id for the call, recorded beside the session's only
  # when the transport gave one.
  defp carrier_call(nil, opts), do: opts
  defp carrier_call(id, opts), do: Keyword.put(opts, :carrier_call_id, id)

  # A create that was cancelled in flight: its session is only closed.
  defp after_session(%{cancel: why} = state) when why in [:owner, :disabled, :shutdown],
    do: begin_end(%{state | engine_stop?: why == :shutdown}, {:cancelled, why})

  defp after_session(state), do: state |> arm_deadlines() |> attach()

  defp session_not_recorded(state, reason) do
    Logger.error("phone call #{state.call_id} session id not recorded: #{describe(reason)}")
    begin_end(state, :session_not_recorded)
  end

  defp attach(state) do
    # The connection is handed both credentials, so that no vendor word it
    # passes on reaches this worker holding either.
    with {:ok, credentials} <- state.credentials.(state.config.(), state.profile),
         {:ok, pid} <-
           state.transport.attach(state.provider_session, credentials, state.transport_opts) do
      %{state | phase: :attaching, connection: pid}
      |> arm(:attach, state.transport.attach_deadline_ms())
    else
      {:error, reason} ->
        Logger.warning("phone call #{state.call_id} connection not started: #{printable(reason)}")
        begin_end(state, :attach_failed)
    end
  end

  defp arm_deadlines(state) do
    state
    |> arm_at(:ringing, state.row.ringing_deadline_at)
    |> arm_at(:deadline, state.row.call_deadline_at)
  end

  # --- the call's connection ----------------------------------------------------------

  defp connection(state, :attached),
    do: %{disarm(state, :attach) | phase: :live, attached?: true}

  defp connection(state, {:attach_failed, reason}) do
    Logger.warning("phone call #{state.call_id} attach failed: #{printable(reason)}")
    begin_end(%{state | connection: nil}, :attach_failed)
  end

  defp connection(state, {:event, event}), do: event(event, state)

  defp connection(state, {:invalid_frame, description}) do
    Logger.debug("phone call #{state.call_id} invalid frame: #{printable(description)}")
    state
  end

  defp connection(state, {:closed, reason}), do: connection_closed(state, reason)

  defp connection_closed(state, reason) do
    state = %{state | connection: nil, attached?: false}

    case state.ending do
      nil -> lost_connection(state, reason)
      %Ending{stage: :speech} -> state |> disarm(:speech) |> close_call()
      %Ending{stage: :draining} -> finalize(state)
      %Ending{} -> state
    end
  end

  defp lost_connection(state, reason) do
    Logger.warning("phone call #{state.call_id} connection lost: #{printable(reason)}")
    begin_end(state, :sideband_lost)
  end

  defp event({:ringing, _progress}, state), do: ringing(state)
  defp event({:answered, _progress}, state), do: answered(state)

  defp event({:call_failed, failure}, state),
    do: begin_end(%{state | call_failed: failure}, Ending.failed_cause(failure))

  defp event({:remote_speech_started, _started}, state), do: heard(state, :remote)
  defp event({:transcript, fragment}, state), do: fragment(state, fragment)
  defp event({:delegation, delegation}, state), do: delegation(state, delegation)

  defp event({:finish, %{reason: reason}}, state) when reason in @finish_reasons,
    do: voice_finished(state, reason)

  defp event({:finish, _malformed}, state) do
    Logger.warning("phone call #{state.call_id} malformed finish event not acted on")
    state
  end

  defp event({:usage, usage}, state), do: usage(state, usage)
  defp event({:session_closed, closed}, state), do: session_closed(state, closed)
  defp event({:dtmf_sent, _ack} = event, state), do: keypad_event(state, event)

  # An error with no words of its own (a refused key's, on a transport that
  # carries the keypad itself) leaves the words kept before it.
  defp event({:vendor_error, error} = event, state),
    do:
      %{state | vendor_error: error.message || error.code || state.vendor_error}
      |> keypad_event(event)

  defp event(other, state) do
    Logger.debug("phone call #{state.call_id} event not acted on: #{event_kind(other)}")
    state
  end

  defp event_kind({kind, type, _event}) when kind in [:unknown, :malformed], do: "#{kind} #{type}"
  defp event_kind(other), do: other |> elem(0) |> to_string()

  defp ringing(%{progress: :connecting} = state),
    do: %{advance(state, "ringing") | progress: :ringing}

  defp ringing(state), do: state

  # Answered says the leg answered, never who: a person, a menu or a machine.
  defp answered(%{answered?: true} = state), do: state

  defp answered(state) do
    %{advance(state, "active") | answered?: true, progress: :active}
    |> disarm(:ringing)
    |> rearm_silence()
    |> await_opening()
  end

  # The recipient may speak first: the opening waits for them, bounded.
  defp await_opening(%{recipient_spoke?: false} = state),
    do: arm(state, :opening, Limits.opening_wait_ms())

  defp await_opening(state), do: state

  # The wait passed with nobody speaking (their words disarm it, `heard/2`):
  # sent once, while the call goes on.
  defp send_opening(%{opening_sent?: false, ending: nil, attached?: true} = state),
    do: %{say(state, nil, state.opening) | opening_sent?: true}

  defp send_opening(state), do: state

  # Cumulative: each snapshot replaces the one before, never adds to it.
  defp usage(state, %{seconds: seconds, context_usage_ratio: ratio}) do
    snapshot = compact(%{"seconds" => seconds, "context_usage_ratio" => ratio})
    record_usage(%{state | usage_seconds: seconds}, snapshot, seconds)
  end

  # The confirmed end is written at once, before anything else is read, so a
  # worker lost from here on leaves a row the Manager settles as ended.
  defp session_closed(state, %{reason: reason, seconds: seconds}) do
    state = %{state | closed: %{reason: reason, seconds: seconds}} |> record_closure()

    case state.ending do
      nil -> begin_end(state, {:remote_closed, reason})
      %Ending{stage: :speech} -> state |> disarm(:speech) |> close_call()
      %Ending{} -> finalize(state)
    end
  end

  # --- the transcript ----------------------------------------------------------------

  defp fragment(%{transcript_full?: true} = state, _fragment), do: state

  defp fragment(state, %{speaker: speaker, text: text} = fragment) do
    if state.transcript_bytes + byte_size(text) > Limits.max_transcript_bytes() do
      begin_end(%{state | transcript_full?: true}, :transcript_limit)
    else
      entry = Map.take(fragment, [:speaker, :text, :start_ms, :end_ms])

      %{
        state
        | transcript: [entry | state.transcript],
          transcript_bytes: state.transcript_bytes + byte_size(text)
      }
      |> heard(speaker)
    end
  end

  # The recipient is heard: by their first words, or, on a transport that
  # knows it before any words come, by their speech starting. Either is
  # evidence the leg is up even when `answered` was missed before the attach.
  defp heard(state, :remote) do
    %{disarm(state, :opening) | recipient_spoke?: true}
    |> answered()
    |> rearm_silence()
  end

  defp heard(state, :assistant), do: %{state | last_assistant_ms: state.monotonic.()}

  defp rearm_silence(%{ending: nil} = state),
    do: arm(state, :silence, Limits.recipient_silence_timeout_ms())

  defp rearm_silence(state), do: state

  # --- delegations ------------------------------------------------------------------

  defp delegation(%{ending: nil} = state, %{id: id, target: target})
       when target in [nil, "client"],
       do: take_delegation(state, id)

  defp delegation(state, _delegation), do: state

  defp take_delegation(state, id) do
    case Delegations.create(state.delegations, id) do
      {:active, record, delegations} -> consume_turn(%{state | delegations: delegations}, record)
      {:pending, _record, delegations} -> %{state | delegations: delegations}
      {:full, delegations} -> say(%{state | delegations: delegations}, id, @busy_line)
      {:duplicate, _delegations} -> state
    end
  end

  defp consume_turn(state, record) do
    case consume(state, :core_turns) do
      :ok ->
        arm(state, {:settle, record.id}, Limits.transcript_settle_ms())

      {:error, {:cap_reached, :core_turns}} ->
        state
        |> say(record.id, @turns_spent_line)
        |> retire(record.id)
        |> begin_end(:core_turn_limit)

      {:error, reason} ->
        Logger.warning(
          "phone call #{state.call_id} backend turn not counted: #{describe(reason)}"
        )

        state |> say(record.id, @failed_line) |> retire(record.id) |> next_delegation()
    end
  end

  # The window is cut after the settle wait: the late fragments are in.
  defp run_turn(state, id) do
    if Delegations.current?(state.delegations, id) do
      handle = new_handle()
      started(state, id, handle, state.delegate.run(turn_request(state, id, handle)))
    else
      state
    end
  end

  defp started(state, id, handle, :ok) do
    {:ok, delegations} = Delegations.start(state.delegations, id, handle)
    arm(%{state | delegations: delegations}, {:turn_timeout, id}, Limits.core_turn_timeout_ms())
  end

  defp started(state, id, _handle, {:error, reason}) do
    Logger.warning("phone call #{state.call_id} backend turn not started: #{printable(reason)}")
    state |> say(id, @failed_line) |> retire(id) |> next_delegation()
  end

  defp turn_request(state, id, handle) do
    %{
      call_id: state.call_id,
      handle: handle,
      delegation_id: id,
      brief: state.brief,
      window: Enum.reverse(state.transcript),
      session_id: state.session_id,
      deadline_ms: Limits.core_turn_timeout_ms(),
      max_steps: Limits.max_agent_steps_per_core_turn(),
      reply_to: self()
    }
  end

  # A result acts only for this call, a delegation still running, and a call
  # not ending: a stale one cannot speak, press or reopen anything.
  defp delegation_result(%{call_id: call_id, ending: nil} = state, call_id, id, result)
       when is_binary(id) do
    case Delegations.finish(state.delegations, id) do
      {:ok, _record, delegations} ->
        %{state | delegations: delegations}
        |> disarm({:turn_timeout, id})
        |> stop_turn_keys(id)
        |> answer_turn(id, result)
        |> next_delegation()

      :stale ->
        Logger.debug("phone call #{state.call_id} stale backend answer ignored")
        state
    end
  end

  defp delegation_result(state, _call_id, _id, _result) do
    Logger.debug("phone call #{state.call_id} backend answer ignored: not current")
    state
  end

  # The reply is already checked and bounded (`PhoneCalls.Disclosure`, the one
  # owner of the append bound, which withholds a longer one).
  defp answer_turn(state, id, {:ok, %{reply: reply} = answer}) when is_binary(reply) do
    state
    |> add_backend(Map.get(answer, :backend_usage))
    |> say_reply(id, String.trim(reply))
  end

  defp answer_turn(state, id, {:error, reason}) do
    Logger.warning("phone call #{state.call_id} backend turn failed: #{printable(reason)}")
    state |> add_backend(nil) |> say(id, @failed_line)
  end

  defp answer_turn(state, id, _malformed) do
    Logger.error("phone call #{state.call_id} backend turn answered in an unknown shape")
    state |> add_backend(nil) |> say(id, @failed_line)
  end

  defp say_reply(state, id, ""), do: say(state, id, @failed_line)
  defp say_reply(state, id, reply), do: say(state, id, reply)

  defp turn_timed_out(state, id) do
    case Delegations.finish(state.delegations, id) do
      {:ok, record, delegations} ->
        %{state | delegations: delegations}
        |> cancel_turn(record)
        |> stop_turn_keys(id)
        |> add_backend(nil)
        |> say(id, @timeout_line)
        |> next_delegation()

      :stale ->
        state
    end
  end

  defp next_delegation(%{ending: nil} = state) do
    case Delegations.promote(state.delegations) do
      {:ok, record, delegations} -> consume_turn(%{state | delegations: delegations}, record)
      :none -> state
    end
  end

  defp next_delegation(state), do: state

  defp retire(state, id) do
    case Delegations.finish(state.delegations, id) do
      {:ok, _record, delegations} -> %{state | delegations: delegations}
      :stale -> state
    end
  end

  # Best effort and never waited on: the fencing is the authority. The stop
  # (in production a call into the gateway queue) runs in a task of the call's
  # own, which is stopped with the call if it is still running then.
  defp cancel_turn(state, %{id: id, handle: handle}) when is_binary(handle) do
    %{delegate: delegate, call_id: call_id} = state
    %{state | tasks: Tasks.start_stop(state.tasks, fn -> delegate.cancel(call_id, id) end)}
  end

  defp cancel_turn(state, _never_started), do: state

  # Backend usage across the call's turns, in the turn's own measure
  # (`Agents.PhoneCallTurn`: `"total_tokens"` and `"iterations"`): numbers
  # summed by key, and the turns that reported none counted apart, since
  # unknown is not zero. No turn reports a cost.
  defp add_backend(%{backend: backend} = state, usage) when is_map(usage) do
    totals =
      Enum.reduce(usage, backend.totals, fn
        {key, value}, acc when is_number(value) ->
          Map.update(acc, to_string(key), value, &(&1 + value))

        _other, acc ->
          acc
      end)

    %{state | backend: %{backend | totals: totals, turns: backend.turns + 1}}
  end

  defp add_backend(%{backend: backend} = state, nil),
    do: %{
      state
      | backend: %{backend | turns: backend.turns + 1, unmeasured: backend.unmeasured + 1}
    }

  defp backend_usage(%{backend: %{turns: 0}}), do: nil

  defp backend_usage(%{backend: backend}) do
    usage = Map.put(backend.totals, "turns", backend.turns)

    if backend.unmeasured == 0,
      do: usage,
      else: Map.put(usage, "turns_unmeasured", backend.unmeasured)
  end

  defp say(%{connection: pid, attached?: true} = state, delegation_id, text)
       when is_pid(pid) and is_binary(text) do
    case state.transport.send_commentary(pid, delegation_id, text) do
      {:ok, _event_id} -> %{state | last_assistant_ms: state.monotonic.()}
      {:error, reason} -> log_unsaid(state, reason)
    end
  end

  defp say(state, _delegation_id, _text), do: state

  defp log_unsaid(state, reason) do
    Logger.warning("phone call #{state.call_id} could not reach the voice: #{printable(reason)}")
    state
  end

  # --- the keypad ----------------------------------------------------------------------

  defp press(state, from, handle, keys) do
    with {:ok, record} <- Delegations.check_handle(state.delegations, handle),
         :ok <- keypad_ready(state) do
      {:deferred, next_key(%{state | keypad: Keypad.new(from, record.id, keys)})}
    end
  end

  defp keypad_ready(%{keypad: %Keypad{}}), do: {:error, :keypad_busy}
  defp keypad_ready(%{phase: :live, ending: nil, attached?: true, answered?: true}), do: :ok
  defp keypad_ready(_state), do: {:error, :not_active}

  defp next_key(%{keypad: keypad} = state) do
    case Keypad.next(keypad) do
      {:press, key} -> count_key(state, key)
      :done -> keypad_done(state, nil)
    end
  end

  # Each key is counted before it goes out; a count that is refused or that
  # timed out sends nothing.
  defp count_key(state, key) do
    case consume(state, :dtmf_keys) do
      :ok ->
        send_key(state, key)

      {:error, {:cap_reached, :dtmf_keys} = cap} ->
        keypad_done(state, cap)

      {:error, reason} ->
        Logger.warning("phone call #{state.call_id} key not counted: #{describe(reason)}")
        keypad_done(state, :not_sent)
    end
  end

  defp send_key(state, key) do
    case state.transport.send_dtmf(state.connection, key) do
      {:ok, event_id} ->
        %{state | keypad: Keypad.pressing(state.keypad, key, event_id)}
        |> arm(:dtmf_ack, Limits.dtmf_ack_timeout_ms())

      {:error, reason} ->
        keypad_done(state, Keypad.send_stopped(reason))
    end
  end

  defp keypad_event(%{keypad: %Keypad{} = keypad} = state, event) do
    case Keypad.acknowledge(keypad, event) do
      {:confirmed, keypad} -> %{disarm(state, :dtmf_ack) | keypad: keypad} |> next_key()
      :refused -> keypad_done(state, :refused)
      :unrelated -> state
    end
  end

  defp keypad_event(state, _event), do: state

  # A turn retired for any reason takes its key presses with it.
  defp stop_turn_keys(%{keypad: %Keypad{} = keypad} = state, id) do
    if Keypad.asked_by?(keypad, id), do: keypad_done(state, :turn_ended), else: state
  end

  defp stop_turn_keys(state, _id), do: state

  defp keypad_done(%{keypad: nil} = state, _stopped), do: state

  defp keypad_done(state, stopped) do
    {from, reply} = Keypad.answer(state.keypad, stopped)
    GenServer.reply(from, reply)
    %{disarm(state, :dtmf_ack) | keypad: nil}
  end

  # --- finish and cancel ------------------------------------------------------------------

  defp finish_request(state, handle, reason, note) do
    with {:ok, record} <- Delegations.check_handle(state.delegations, handle),
         :ok <- finish_ready(state) do
      finish = %{reason: reason, note: note}
      {:ok, finish_taken(%{state | finish: finish, finishing_turn: record.id})}
    end
  end

  defp finish_ready(%{phase: :live, ending: nil}), do: :ok
  defp finish_ready(_state), do: {:error, :not_active}

  # The voice ended the conversation itself: taken as a backend turn's finish
  # is, with no note and no finishing turn, and with no wait for speech, which
  # the transport says has been played.
  defp voice_finished(state, reason) do
    case finish_ready(state) do
      :ok ->
        %{state | finish: %{reason: reason, note: nil}}
        |> begin_end({:finish, reason}, speech_played?: true)

      {:error, :not_active} ->
        Logger.debug("phone call #{state.call_id} voice's finish not acted on: not active")
        state
    end
  end

  # The conversation is over: the ending begins now, for every reason. The
  # finishing turn is retired, never stopped (`stopped_turn/2`), and its reply
  # never said; the hangup waits only for the voice's own speech to go quiet
  # (not on voicemail, `Call.Ending`).
  defp finish_taken(%{finish: %{reason: reason}} = state), do: begin_end(state, {:finish, reason})

  # Remembered while the create is in flight: the first cancel's reason, but
  # an engine stop always, whatever came before it, so the end fits the drain.
  defp cancel_call(%{phase: phase} = state, :shutdown) when phase in [:dispatching, :creating],
    do: %{state | cancel: :shutdown}

  defp cancel_call(%{phase: phase} = state, why) when phase in [:dispatching, :creating],
    do: %{state | cancel: state.cancel || why}

  defp cancel_call(%{phase: phase} = state, :shutdown) when phase in [:attaching, :live],
    do: begin_end(%{state | engine_stop?: true}, {:cancelled, :shutdown})

  defp cancel_call(%{phase: phase} = state, why) when phase in [:attaching, :live],
    do: begin_end(state, {:cancelled, why})

  # In the ending tail only the engine's stop changes anything: it shortens
  # the tail to fit the stop's drain.
  defp cancel_call(%{phase: phase, engine_stop?: false} = state, :shutdown)
       when phase in [:ending, :finalizing],
       do: engine_stops(%{state | engine_stop?: true})

  defp cancel_call(state, _why), do: state

  defp engine_stops(%{phase: :finalizing} = state) do
    %{state | tasks: Tasks.shutdown(state.tasks, :extract)}
    |> disarm(:extract_watchdog)
    |> report_reading({:not_read, :not_read})
  end

  defp engine_stops(%{ending: %Ending{stage: :speech}} = state),
    do: state |> disarm(:speech) |> close_call()

  defp engine_stops(%{ending: %Ending{stage: :hangup}} = state) do
    if Tasks.running?(state.tasks, :hangup),
      do: arm(state, :hangup_watchdog, Limits.shutdown_hangup_wait_ms()),
      else: state |> disarm(:hangup_resend) |> drain_or_finalize()
  end

  # Draining: bounded by the drain, which the stop's own budget includes.
  defp engine_stops(state), do: state

  # --- ending ------------------------------------------------------------------------------

  defp begin_end(state, cause), do: begin_end(state, cause, [])

  defp begin_end(%{ending: %Ending{}} = state, _cause, _opts), do: state

  defp begin_end(state, cause, opts) do
    %{state | phase: :ending, ending: Ending.new(cause, opts)}
    |> disarm_all()
    |> stop_attaching()
    |> stop_backend_work()
    |> await_speech()
  end

  defp stop_attaching(%{attached?: false, connection: pid} = state) when is_pid(pid) do
    state.transport.stop(pid)
    %{state | connection: nil}
  end

  defp stop_attaching(state), do: state

  # A turn retired here ran and never answered: it counts as a backend turn
  # whose usage is unknown, as a turn past its time does. One that had not
  # started yet ran nothing.
  defp stop_backend_work(state) do
    {running, delegations} = Delegations.stop_all(state.delegations)

    running
    |> Enum.reduce(%{state | delegations: delegations}, &stopped_turn(&2, &1))
    |> keypad_done(:call_ending)
  end

  # The turn that asked for the finish is left to run: it is waiting on its
  # own `phone_call_end` call to this worker, and a stop sent now would race
  # that call's return and could kill the turn before its one tool event. Its
  # record is retired all the same, so its controls are refused and its
  # answer is ignored; it ends by itself (see the moduledoc).
  defp stopped_turn(%{finishing_turn: id} = state, %{id: id, handle: handle})
       when is_binary(handle),
       do: add_backend(state, nil)

  defp stopped_turn(state, %{handle: handle} = record) when is_binary(handle),
    do: state |> cancel_turn(record) |> add_backend(nil)

  defp stopped_turn(state, _never_started), do: state

  defp await_speech(state) do
    if speaking?(state) and Ending.waits_for_speech?(state.ending, state.engine_stop?),
      do: state |> put_stage(:speech) |> arm(:speech, Limits.speech_quiet_ms()),
      else: close_call(state)
  end

  defp speech_check(state) do
    case Ending.speech_checked(state.ending, speaking?(state), state.engine_stop?) do
      {:wait, ending} -> arm(%{state | ending: ending}, :speech, Limits.speech_quiet_ms())
      :done -> close_call(state)
    end
  end

  defp speaking?(%{attached?: true, closed: nil, last_assistant_ms: said} = state)
       when is_integer(said),
       do: state.monotonic.() - said < Limits.speech_quiet_ms()

  defp speaking?(_state), do: false

  defp close_call(state) do
    state = advance(state, "closing")

    if state.closed,
      do: finalize(state),
      else: state |> put_stage(:hangup) |> request_hangup(:first)
  end

  # One try: its request counted on the row before it goes out, so the
  # session's requests stay within `Limits.max_hangup_requests/0` whoever
  # sends them. A count the store refused or did not answer sends nothing
  # and is answered as a request that never left; one at the cap ends the
  # tries.
  defp request_hangup(state, try) do
    state = %{state | hangup_started_ms: state.hangup_started_ms || state.monotonic.()}

    case consume(state, :cleanup_attempts) do
      :ok ->
        start_hangup(state, try)

      {:error, {:cap_reached, :cleanup_attempts} = cap} ->
        hangups_spent(state, cap)

      {:error, reason} ->
        Logger.warning("phone call #{state.call_id} hangup not counted: #{describe(reason)}")
        hangup_answered(state, {:error, {:not_sent, {:cleanup_not_counted, reason}}})
    end
  end

  # The words kept are the last try's: a request's failure, or, when this
  # worker made no try before, why none was made.
  defp hangups_spent(state, cap) do
    Logger.warning("phone call #{state.call_id} hangup not requested: #{describe(cap)}")

    if state.hangup_error,
      do: drain_or_finalize(state),
      else: after_hangup(state, {:error, {:not_sent, {:cleanup_not_counted, cap}}})
  end

  defp start_hangup(state, try) do
    %{transport: transport, transport_opts: opts, credentials: credentials, config: config} =
      state

    %{provider_session: session_id, profile: profile} = state

    state
    |> start_task(:hangup, fn ->
      hangup_once(transport, opts, credentials.(config.(), profile), session_id)
    end)
    |> arm(:hangup_watchdog, hangup_wait_ms(state, try))
  end

  defp hangup_once(transport, opts, {:ok, credentials}, session_id),
    do: transport.hangup(session_id, credentials, opts)

  defp hangup_once(_transport, _opts, {:error, reason}, _session_id),
    do: {:error, {:not_sent, reason}}

  # The engine's stop waits less for the hangup, so the call's end fits the
  # stop's drain (`Limits.shutdown_drain_ms/0`): the call's first try has the
  # stop's whole wait, and a further one only what is left of that wait from
  # the first, so every request of a stop ends inside it. Unanswered, it is
  # left as any hangup whose watchdog fired.
  defp hangup_wait_ms(%{engine_stop?: true} = state, :further),
    do: max(stop_wait_left(state), 0)

  defp hangup_wait_ms(%{engine_stop?: true}, :first), do: Limits.shutdown_hangup_wait_ms()
  defp hangup_wait_ms(_state, _try), do: Limits.hangup_wait_ms()

  # What is left of the stop's wait for hangups, counted from the call's
  # first try.
  defp stop_wait_left(state), do: Limits.shutdown_hangup_wait_ms() - hangup_elapsed(state)

  defp hangup_elapsed(state), do: state.monotonic.() - state.hangup_started_ms

  # The one rule (`CallTransport.hangup_again?/1`): an answer that neither
  # ended the call nor proved it over (refused, unknown, never left) is
  # followed by another try, spaced, inside the window, and only once it is
  # in, so no two are ever in flight. An accepted one is not repeated: the
  # drain waits for the close it may bring.
  defp hangup_answered(state, result) do
    if CallTransport.hangup_again?(result) and resend_in_window?(state),
      do: state |> hangup_noted(result) |> arm(:hangup_resend, Limits.hangup_resend_spacing_ms()),
      else: after_hangup(state, result)
  end

  # Whether a further try may be armed. Outside a stop: while it would start
  # inside the window from the first. In the engine's stop: only while, once
  # the spacing has passed, a request would still have
  # `Limits.shutdown_hangup_min_wait_ms/0` of the stop's wait left.
  defp resend_in_window?(%{engine_stop?: true} = state) do
    stop_wait_left(state) - Limits.hangup_resend_spacing_ms() >=
      Limits.shutdown_hangup_min_wait_ms()
  end

  defp resend_in_window?(state),
    do: hangup_elapsed(state) + Limits.hangup_resend_spacing_ms() <= Limits.cleanup_window_ms()

  # A further try, come due. In the engine's stop it is made only while that
  # much is still left: with less, none is counted or sent, and the call goes
  # on to its drain as it does when the stop's wait runs out.
  defp next_hangup(%{engine_stop?: true} = state) do
    if stop_wait_left(state) >= Limits.shutdown_hangup_min_wait_ms(),
      do: request_hangup(state, :further),
      else: drain_or_finalize(state)
  end

  defp next_hangup(state), do: request_hangup(state, :further)

  defp after_hangup(state, result), do: state |> hangup_noted(result) |> drain_or_finalize()

  defp drain_or_finalize(state) do
    if state.attached? and is_nil(state.closed),
      do: state |> put_stage(:draining) |> arm(:drain, Limits.terminal_drain_ms()),
      else: finalize(state)
  end

  # The words kept are the last answer's: one that took the hangup leaves no
  # failure of an earlier try behind it.
  defp hangup_noted(state, {:ok, :accepted}), do: %{state | hangup_error: nil}

  defp hangup_noted(state, {:ok, {:already_ended, nil, _vendor}}) do
    Logger.info("phone call #{state.call_id} hangup: the call had nothing left to end")
    %{state | hangup_error: nil}
  end

  defp hangup_noted(state, {:ok, {:already_ended, status, _vendor}}) do
    Logger.info("phone call #{state.call_id} hangup: the provider had nothing to end (#{status})")
    %{state | hangup_error: nil}
  end

  defp hangup_noted(state, {:error, {:rejected, status, vendor}}),
    do: %{state | hangup_error: "rejected, HTTP #{status}: #{vendor_words(vendor) || "no words"}"}

  defp hangup_noted(state, {:error, reason}), do: %{state | hangup_error: describe(reason)}

  # The call's one outcome reading (M94 §10): `finalize/1` runs only in the
  # ending phase, which it leaves for good, and it is `extract/1`'s only
  # caller, so no call reads its outcome twice.
  defp finalize(%{phase: :ending} = state) do
    %{close_connection(state) | tasks: Tasks.shutdown(state.tasks, :hangup)}
    |> disarm_all()
    |> Map.put(:phase, :finalizing)
    |> extract()
  end

  defp close_connection(%{connection: pid} = state) when is_pid(pid) do
    state.transport.close(pid)
    %{state | connection: nil, attached?: false}
  end

  defp close_connection(state), do: state

  defp put_stage(state, stage), do: %{state | ending: Ending.put_stage(state.ending, stage)}

  # --- finalizing ----------------------------------------------------------------------------

  defp extract(%{engine_stop?: true} = state), do: report_reading(state, {:not_read, :not_read})

  defp extract(%{transcript_full?: true} = state),
    do: report_reading(state, {:not_read, :not_read})

  defp extract(state) do
    %{outcome: outcome, brief: brief} = state
    entries = Enum.reverse(state.transcript)
    facts = %{answered: state.answered?, end_reason: Ending.end_reason(state.ending)}
    opts = [started_at: state.row.dispatch_claimed_at, session_id: state.session_id]
    watchdog_ms = Limits.result_extraction_timeout_ms() + Limits.result_extraction_grace_ms()

    state
    |> start_task(:extract, fn -> extraction(outcome, brief, entries, facts, opts) end)
    |> arm(:extract_watchdog, watchdog_ms)
  end

  defp extraction(outcome, brief, entries, facts, opts) do
    case outcome.extract(brief, entries, facts, opts) do
      {:ok, %Outcome{} = extracted} -> {:ok, extracted}
      other -> {:error, {:unexpected, other}}
    end
  end

  # Every way to the report passes here, so one place decides whether the
  # result was read: the reader's outcome, or why there is none.
  defp report_reading(state, result) do
    case reading(state, result) do
      {:read, report} -> report_outcome(state, report)
      {:not_read, report} -> report_outcome(state, with_last_words(state, report))
    end
  end

  # Not read: the reader itself failed (its class kept as the reason), or the
  # worker never got a reading (the engine stopped, the transcript reached its
  # bound, the reading ran out of time or crashed).
  defp reading(state, {:ok, %Outcome{extraction: {:failed, _class, _detail}} = outcome}),
    do: {:not_read, state.outcome.to_report(outcome)}

  defp reading(state, {:ok, %Outcome{} = outcome}), do: {:read, state.outcome.to_report(outcome)}
  defp reading(_state, {:not_read, code}), do: {:not_read, Outcome.unread_report(code)}

  defp reading(_state, {:error, :extraction_timeout}),
    do: {:not_read, Outcome.unread_report(:extraction_timeout)}

  defp reading(state, failed) do
    Logger.warning("phone call #{state.call_id} outcome not read: #{printable(failed)}")
    {:not_read, Outcome.unread_report(:extraction_crashed)}
  end

  # A result not read carries the call's last words as its evidence, when
  # anyone said any (`Call.LastWords`); the end report fits it
  # (`Outcome.fit_report/1`).
  defp with_last_words(state, report),
    do: Map.put(report, :evidence, state.transcript |> Enum.reverse() |> LastWords.evidence())

  defp report_outcome(state, outcome) do
    failure =
      Ending.failure_reason(state.ending, %{
        engine_stopping?: state.engine_stop?,
        closed?: not is_nil(state.closed),
        hangup_error: state.hangup_error
      })

    report(state, state.dispatch, failure, vendor_message(state), outcome)
  end

  # The one end report, then the worker stops (`noreply/1`); a turn's stop
  # still running ends with it.
  defp report(state, dispatch, failure_reason, vendor_message \\ nil, outcome \\ nil) do
    report =
      EndReport.build(%{
        dispatch: dispatch,
        finalized?: not is_nil(state.closed),
        closed_seconds: state.closed && state.closed.seconds,
        usage_seconds: state.usage_seconds,
        call_failed?: not is_nil(state.call_failed),
        failure_reason: failure_reason,
        vendor_message: vendor_message,
        outcome: outcome,
        finish: state.finish,
        backend_usage: backend_usage(state)
      })

    :ok = Manager.report_end(state.manager, state.call_id, report)

    %{state | phase: :reported, dispatch: dispatch, tasks: Tasks.shutdown_stops(state.tasks)}
  end

  defp vendor_message(%{call_failed: %{} = failure} = state),
    do: failure.message || failure.code || state.vendor_error

  defp vendor_message(state), do: state.vendor_error

  # --- timers and tasks --------------------------------------------------------------------

  defp timer(state, kind, token) do
    case Timers.take(state.timers, kind, token) do
      {:fired, timers} -> fired(%{state | timers: timers}, kind)
      :stale -> state
    end
  end

  defp fired(state, :create_watchdog), do: task_expired(state, :create)
  defp fired(state, :hangup_watchdog), do: task_expired(state, :hangup)
  defp fired(state, :hangup_resend), do: next_hangup(state)
  defp fired(state, :extract_watchdog), do: task_expired(state, :extract)
  defp fired(state, :attach), do: begin_end(state, :attach_timeout)
  defp fired(%{answered?: false} = state, :ringing), do: begin_end(state, :no_answer)
  defp fired(state, :ringing), do: state
  defp fired(state, :deadline), do: begin_end(state, :deadline)
  defp fired(state, :silence), do: begin_end(state, :recipient_silence)
  defp fired(state, {:settle, id}), do: run_turn(state, id)
  defp fired(state, {:turn_timeout, id}), do: turn_timed_out(state, id)
  defp fired(state, :dtmf_ack), do: keypad_done(state, :ack_timeout)
  defp fired(state, :speech), do: speech_check(state)
  defp fired(state, :opening), do: send_opening(state)
  defp fired(state, :drain), do: finalize(state)

  defp arm(state, kind, ms), do: %{state | timers: Timers.arm(state.timers, kind, ms)}

  defp arm_at(state, kind, %DateTime{} = at),
    do: arm(state, kind, max(DateTime.diff(at, now(state), :millisecond), 0))

  defp disarm(state, kind), do: %{state | timers: Timers.disarm(state.timers, kind)}
  defp disarm_all(state), do: %{state | timers: Timers.disarm_all(state.timers)}

  defp start_task(state, kind, fun), do: %{state | tasks: Tasks.start(state.tasks, kind, fun)}

  defp task_message(state, ref, message) do
    case Tasks.owner(state.tasks, ref) do
      {:named, kind} -> task_done(%{state | tasks: Tasks.drop(state.tasks, ref)}, kind, message)
      :stop -> stop_answered(%{state | tasks: Tasks.drop(state.tasks, ref)}, message)
      :none -> state
    end
  end

  # A turn's stop has answered, or ended without answering; either way the
  # call goes on as it was (the fencing already holds).
  defp stop_answered(state, {:down, reason}) do
    Logger.warning("phone call #{state.call_id} turn stop ended early: #{printable(reason)}")
    state
  end

  defp stop_answered(state, {:result, _answer}), do: state

  defp task_expired(state, kind) do
    case Tasks.expire(state.tasks, kind) do
      {:result, result, tasks} -> task_done(%{state | tasks: tasks}, kind, {:result, result})
      {:killed, tasks} -> task_done(%{state | tasks: tasks}, kind, {:down, :watchdog})
      :none -> state
    end
  end

  defp task_done(state, :create, message),
    do: state |> disarm(:create_watchdog) |> created(task_result(:create, message))

  defp task_done(state, :hangup, message),
    do: state |> disarm(:hangup_watchdog) |> hangup_answered(task_result(:hangup, message))

  defp task_done(state, :extract, message),
    do: state |> disarm(:extract_watchdog) |> report_reading(task_result(:extract, message))

  # A hangup's answer is taken in through the seam, so one no transport may
  # give is an unknown answer here, never this worker's crash. A task that
  # crashed, or was stopped at its watchdog, answered nothing.
  defp task_result(:hangup, {:result, result}), do: CallTransport.hangup_answer(result)
  defp task_result(_kind, {:result, result}), do: result

  # A crash's reason carries what the task held (the create's request, the
  # key and the trunk password in it; what was said), so the words kept of it
  # are its codes (`Call.Printable.reason/1`).
  defp task_result(:create, {:down, reason}),
    do: {:error, {:unknown, {:create_stopped, Printable.reason(reason)}}}

  defp task_result(:hangup, {:down, reason}),
    do: {:error, {:unknown, {:hangup_stopped, Printable.reason(reason)}}}

  defp task_result(:extract, {:down, :watchdog}), do: {:error, :extraction_timeout}

  defp task_result(:extract, {:down, reason}),
    do: {:error, {:extraction_stopped, Printable.reason(reason)}}

  # --- the ledger -------------------------------------------------------------------------

  # Each write below is bounded (`{:error, :timeout}` when the store does not
  # answer). Progress, usage and the closure are records, not guards: one that
  # fails is logged once a call for its kind, and the call goes on.
  defp advance(%{provider_session: nil} = state, _step), do: state

  defp advance(state, step) do
    case state.ledger.advance(state.call_id, step, now(state), server: state.repo) do
      {:ok, _row} -> state
      {:error, reason} -> log_ledger(state, :advance, reason)
    end
  end

  # A guard: anything but `:ok`, a timeout included, means the side effect it
  # pays for does not happen.
  defp consume(state, counter) do
    case state.ledger.consume(state.call_id, counter, server: state.repo) do
      {:ok, _row} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp record_usage(state, snapshot, seconds) do
    seconds = Ledger.whole_voice_seconds(seconds)

    case state.ledger.record_usage(state.call_id, snapshot, seconds, server: state.repo) do
      {:ok, _row} -> state
      {:error, reason} -> log_ledger(state, :usage, reason)
    end
  end

  defp record_closure(%{closed: closed} = state) do
    closure = %{at: now(state), reason: closed.reason, voice_seconds: closed.seconds}

    case state.ledger.record_closure(state.call_id, closure, server: state.repo) do
      {:ok, _row} -> state
      {:error, reason} -> log_ledger(state, :closure, reason)
    end
  end

  defp log_ledger(state, kind, reason) do
    if MapSet.member?(state.ledger_logged, kind) do
      state
    else
      Logger.warning("phone call #{state.call_id} #{kind} not recorded: #{describe(reason)}")
      %{state | ledger_logged: MapSet.put(state.ledger_logged, kind)}
    end
  end

  # --- state ------------------------------------------------------------------------------

  defp build_state(args) do
    %Brief{} = brief = Map.fetch!(args, :brief)
    %{carrier_profile: profile_id} = row = Map.fetch!(args, :row)
    profile = CarrierProfile.fetch!(profile_id)

    struct!(__MODULE__,
      call_id: Map.fetch!(args, :call_id),
      row: row,
      brief: brief,
      manager: Map.fetch!(args, :manager),
      repo: Map.fetch!(args, :repo),
      now_fn: fetch_fun!(args, :now_fn, 0),
      session_id: Map.fetch!(args, :session_id),
      parent_session: Map.fetch!(args, :parent_session),
      registry: Map.get(args, :registry, CallControls.registry_name()),
      profile: profile,
      transport: Map.get(args, :transport, profile.transport),
      transport_opts: Map.get(args, :transport_opts, []),
      delegate: Map.get(args, :delegate),
      readiness: Map.get(args, :readiness, &Readiness.current/1),
      ledger: Map.get(args, :ledger, Ledger),
      outcome: Map.get(args, :outcome, Outcome),
      prompt: Map.get(args, :prompt, Prompt),
      config: Map.get(args, :config, &Config.get/0),
      credentials: Map.get(args, :credentials, &Config.credentials/2),
      monotonic: Map.get(args, :monotonic, &monotonic_ms/0),
      timers: Timers.new(Map.get(args, :schedule, &send_after/2)),
      tasks: Tasks.new()
    )
  end

  defp fetch_fun!(args, key, arity) do
    case Map.fetch!(args, key) do
      fun when is_function(fun, arity) ->
        fun

      other ->
        raise ArgumentError, "#{key} must be a #{arity}-arity function, got: #{inspect(other)}"
    end
  end

  defp send_after(message, ms), do: Process.send_after(self(), message, ms)
  defp monotonic_ms, do: System.monotonic_time(:millisecond)
  defp now(state), do: state.now_fn.()

  # --- helpers ------------------------------------------------------------------------------

  defp new_handle,
    do: @handle_bytes |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  # The HTTP status a provider's words came with, as the failure word writes
  # it; words that came with none name none.
  defp http_status(nil), do: ""
  defp http_status(status) when is_integer(status), do: ": HTTP #{status}"

  defp vendor_words(%{} = vendor), do: vendor[:message] || vendor[:code] || vendor[:type]
  defp vendor_words(_vendor), do: nil

  defp compact(map), do: map |> Enum.reject(fn {_key, value} -> is_nil(value) end) |> Map.new()

  defp describe(term), do: inspect(term, limit: 8, printable_limit: 200)

  # What the log keeps of a reason that can carry a call's words (the
  # vendor's, a crash's frames, a task's answer): its codes. A store's own
  # errors are printed by `describe/1`.
  defp printable(reason), do: inspect(Printable.reason(reason))
end
