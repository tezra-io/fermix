defmodule FermixCore.Realtime.OpenAILiveRtc do
  @moduledoc """
  The WebRTC connection of a GPT-Live call (M117 Stage 3): the second
  `live_client` of `LiveSessionServer`, the one on which the voice model sees
  the pictures the call shows. It speaks to the session as `OpenAILiveClient`
  does, with the same three functions (`start_link/1`, `send_event/2`,
  `close/1`) and the same three messages to its parent
  (`{:openai_live_event, decoded}`, `{:openai_live_disconnect, status}`,
  `{:openai_live_error, reason}`), and adds `picture/4` and `picture_off/1`.

  ## The helper

  One client owns one `fermix-webrtc` helper process and its one connection,
  held to `OpenAILiveRtc.Protocol` (`priv/webrtc_helper/PROTOCOL.md`). It is
  spawned as `PhoneCalls.PhoneLeg` spawns `fermix-sip`: no arguments, an
  empty environment, its own process group, on macOS through the `disclaim`
  exec shim (`PhoneLeg.spawn_plan/3`; a missing shim refuses). The helper
  holds no key and makes no request. A helper this build does not carry is a
  fact of the build (`available?/1`), which `LiveSessionServer` reads before
  it picks this connection; nothing here falls back to the WebSocket.

  ## Starting

  `start_link/1` refuses before it spawns anything when the network proxy
  would carry the API's host (`:proxy_unsupported_transport`), as the
  WebSocket client does: the helper's UDP cannot go through a proxy. The
  helper says `hello` and the client opens the connection with video. The
  helper's `offer` and the session's first `session.start` together make the
  create: the client posts the start's session with the offer as the
  transport's `sdp` (`PhoneCalls.OpenAILive.create_session/2`, the phone
  call's create with the WebRTC transport: the same session, and no audio
  format, which WebRTC negotiates), in a task, so the client keeps answering
  while it waits. OpenAI's answer goes to the helper, and from `connected` on
  the client relays:

    * a `received` event is decoded as a WebSocket frame is
      (`OpenAILiveClient.decode_server_event/1`) and reaches the parent as
      `{:openai_live_event, decoded}`, or `{:openai_live_error, reason}`;
    * the helper's 20 ms of the voice reach the parent as the same
      `{:openai_live_event, {:audio_delta, base64}}` the WebSocket's
      `session.output_audio.delta` decodes to;
    * a `session.input_audio.append` the session sends is microphone audio,
      written as the helper's `audio` op; every other event is written as
      `send`.

  Before `connected` only the one `session.start` is taken; any other event
  is `{:error, :provider_not_connected}`, which the session reports and goes
  on. A create OpenAI refuses over the start's `session.input` is not an end:
  the parent hears it as the WebSocket's `error` event naming that field (its
  type, code and `param`, never OpenAI's message, which may quote the chat),
  and the client takes one more `session.start`, which makes the create again
  on the same offer, as the session's start without its input (M56 §8). A picture before `connected` waits, the newest only, and goes as the
  connection comes up.

  ## The microphone

  The helper holds at most 2 s of microphone audio and plays it on its own
  clock, never dropping any to catch up, so audio sent ahead of its clock
  stays as delay until the microphone next falls behind it, and audio past
  2 s ends the call. So `LiveSessionServer` holds no microphone audio while
  a call on this connection starts (what the owner says before the session
  starts is not heard; the voice greets the owner first), and the client
  keeps what the helper holds, by the engine's clock, to at most
  `@mic_hold_ms` (two of the pet's 100 ms chunks): a chunk that comes in a
  burst and would take it past is dropped, counted and logged (the first and
  every 20th, and the total as the client ends). The owner's voice reaches
  OpenAI at most 200 ms behind the microphone.

  ## Ending

  Every end the helper or the create brings tells the parent once, as
  `{:openai_live_disconnect, %{reason: reason, detail: sentence}}`: `reason`
  is `:provider_refused` before `connected` (the call never reached the
  voice) and `:provider_disconnected` after, and `sentence` says which end
  it was in its own words: each of the helper's `failed` reasons, its
  `error`, each way it can crash (no `hello`, no offer, no connection, an
  exit the protocol does not allow, a line that breaks the protocol, a helper
  that stopped reading) and the create's refusal in OpenAI's own words. A
  `failed` with `channel_closed` after OpenAI's `session.closed` is the
  session's own end and tells nothing. `close/1` writes `close`, gives the
  helper its 2 s to exit, then kills its process group, and returns once the
  helper is gone (`PhoneLeg.stop/1` waits the same way): the session calls it
  as it ends, and a client whose parent exits is ended at once. The client
  ends however the helper does, and its port closing is the helper's `close`
  too.

  ## What it keeps

  The API key, only to make the create; `format_status/1` prints neither it
  nor a picture nor audio.
  """

  use GenServer, restart: :temporary

  require Logger

  alias FermixCore.Net.Egress
  alias FermixCore.PhoneCalls.OpenAILive
  alias FermixCore.PhoneCalls.PhoneLeg
  alias FermixCore.ProcessGroup
  alias FermixCore.Realtime.CallFrames
  alias FermixCore.Realtime.OpenAILiveClient
  alias FermixCore.Realtime.OpenAILiveRtc.Protocol

  @url OpenAILive.api_base_url()
  # The helper's own bounds (PROTOCOL.md): `hello` within 10 s of spawn, the
  # offer (or `failed`) within 5 s of `open`, `connected` (or `failed`) within
  # 10 s of the answer, and an exit within 2 s of its last event or of
  # `close`. A bound the helper reports on itself is waited 2 s longer, so its
  # own end is the one told. The create is the client's own: 10 s for OpenAI's
  # answer.
  @hello_timeout_ms 10_000
  @exit_grace_ms 2_000
  @offer_timeout_ms 5_000 + @exit_grace_ms
  @create_timeout_ms 10_000
  @connect_timeout_ms 10_000 + @exit_grace_ms
  # A `close/1` waits out the helper's exit grace, and a moment for its kill.
  @close_call_ms @exit_grace_ms + 1_000
  # What the helper may hold of the microphone, by the engine's clock (the
  # moduledoc's The microphone): a tenth of the helper's 2 s.
  @mic_hold_ms 200
  @mic_bytes_per_ms 48
  # What the port may queue for the helper before it counts as busy: four of
  # the protocol's longest lines. A still's line is longer than the pipe takes
  # at once, so the port always queues some of it for a moment; only a helper
  # that has stopped reading lets the queue reach this.
  @port_busy_high 4 * Protocol.max_line_bytes()
  @port_busy_low div(@port_busy_high, 2)

  @typedoc "Where the connection is, as far as the client has heard."
  @type phase :: :starting | :opened | :offered | :creating | :answered | :connected | :over

  @doc "The API origin the create goes to."
  @spec url() :: String.t()
  def url, do: @url

  @doc """
  The longest a start can take before the client ends it in its own words:
  the helper's `hello`, its offer, the create and the connection, each at its
  bound. The session's own start deadline waits past it.
  """
  @spec start_bound_ms() :: pos_integer()
  def start_bound_ms,
    do: @hello_timeout_ms + @offer_timeout_ms + @create_timeout_ms + @connect_timeout_ms

  @doc "Where a build carries the helper."
  @spec default_binary_path() :: Path.t()
  def default_binary_path,
    do: Application.app_dir(:fermix_core, "priv/webrtc_helper/bin/fermix-webrtc")

  @doc """
  Whether a call can take this connection here: on macOS, with the helper in
  this build and the `disclaim` shim beside it. `opts` are `start_link/1`'s
  `:binary_path`, `:os_type` and `:shim_path`.
  """
  @spec available?(keyword()) :: boolean()
  def available?(opts \\ []) when is_list(opts) do
    Keyword.get_lazy(opts, :os_type, &:os.type/0) == {:unix, :darwin} and
      match?({:ok, _spawn}, plan(opts))
  end

  @doc """
  Starts the helper for one call, linked to the caller.

  `:url` is the API origin (`url/0`), `:headers` the `Authorization` the
  WebSocket client would send (`OpenAILiveClient.headers/1`), whose key the
  create carries, and `:parent` the pid every message goes to. The rest are
  seams: `:egress` (default `Egress.active/0`), `:binary_path` (default
  `default_binary_path/0`), `:os_type` and `:shim_path` (the spawn plan's),
  `:clock` (milliseconds, default monotonic), and the bounds
  `:hello_timeout_ms`, `:offer_timeout_ms`, `:create_timeout_ms`,
  `:connect_timeout_ms` and `:exit_grace_ms`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    url = Keyword.fetch!(opts, :url)
    parent = Keyword.fetch!(opts, :parent)
    egress = Keyword.get_lazy(opts, :egress, &Egress.active/0)

    with :ok <- Egress.ensure_direct(url, egress),
         {:ok, api_key} <- bearer_key(Keyword.fetch!(opts, :headers)),
         {:ok, spawn} <- plan(opts) do
      config = %{url: url, egress: egress, api_key: api_key, timeouts: timeouts(opts)}
      GenServer.start_link(__MODULE__, {parent, spawn, config, clock(opts)})
    end
  end

  @doc """
  One client event for the session. The first `session.start` makes the
  create; until `connected` nothing else is taken.
  """
  @spec send_event(pid(), map()) :: :ok | {:error, term()}
  def send_event(pid, event) when is_pid(pid) and is_map(event),
    do: GenServer.call(pid, {:event, event})

  @doc """
  Closes the connection: `close`, then the helper's 2 s to exit, its process
  group killed past them. Returns once the helper is gone, so a session that
  ends right after still gives it that time; a client already gone is closed.
  """
  @spec close(pid()) :: :ok
  def close(pid) when is_pid(pid) do
    GenServer.call(pid, :close, @close_call_ms)
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal] -> :ok
  end

  @doc """
  Shows the voice `jpeg`, whose own sides are `width` by `height`
  (`Realtime.JpegSides`), until the next picture or `picture_off/1`.
  """
  @spec picture(pid(), binary(), pos_integer(), pos_integer()) :: :ok
  def picture(pid, jpeg, width, height)
      when is_pid(pid) and is_binary(jpeg) and is_integer(width) and is_integer(height),
      do: GenServer.cast(pid, {:picture, jpeg, width, height})

  @doc "Stops showing the voice a picture."
  @spec picture_off(pid()) :: :ok
  def picture_off(pid) when is_pid(pid), do: GenServer.cast(pid, :picture_off)

  # -- callbacks -----------------------------------------------------------------

  @impl true
  def init({parent, {executable, args}, config, clock}) do
    Process.flag(:trap_exit, true)

    case open_port(executable, args) do
      {:ok, port, os_pid} -> {:ok, arm(new_state(parent, port, os_pid, config, clock), :hello)}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def handle_call({:event, event}, _from, state) do
    {answer, state} = event_op(state, event)
    reply(answer, state)
  end

  def handle_call(:close, from, state),
    do: noreply(close_op(%{state | closers: [from | state.closers]}))

  @impl true
  def handle_cast({:picture, jpeg, width, height}, state),
    do: noreply(picture_op(state, {jpeg, width, height}))

  def handle_cast(:picture_off, state), do: noreply(picture_op(state, nil))

  @impl true
  def handle_info({port, {:data, {:noeol, chunk}}}, %{port: port} = state),
    do: noreply(buffer(state, chunk))

  def handle_info({port, {:data, {:eol, chunk}}}, %{port: port} = state),
    do: noreply(line(state, chunk))

  def handle_info({port, {:exit_status, status}}, %{port: port} = state),
    do: noreply(exited(%{state | port: nil}, status))

  # A port that closed with no exit status does not prove the helper is gone:
  # its group is killed.
  def handle_info({:EXIT, port, reason}, %{port: port} = state) when is_port(port) do
    kill_group(state.os_pid)
    state = report(%{state | port: nil}, {:crashed, {:port_closed, reason}})
    noreply(finish(state, :crashed))
  end

  def handle_info({ref, result}, %{create: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    noreply(created(cancel(%{state | create: nil}, :create), result))
  end

  def handle_info({:DOWN, ref, :process, _task, reason}, %{create: %Task{ref: ref}} = state) do
    state = cancel(%{state | create: nil}, :create)
    noreply(created(state, {:error, {:create_crashed, reason}}))
  end

  def handle_info({:timeout, ref, kind}, state) when is_reference(ref),
    do: noreply(timer(state, kind, ref))

  # A finished task's exit, a closed port's last messages, a cancelled timer's.
  def handle_info(_late, state), do: noreply(state)

  # A create still in flight is let go: its session, if OpenAI makes one, is
  # never connected.
  @impl true
  def terminate(_reason, state) do
    if state.create, do: Task.shutdown(state.create, :brutal_kill)
    close_port(state.port)
    kill_group(state.os_pid)
    log_mic_drops(state)
    :ok
  end

  @doc """
  The client's status as a crash report or `:sys.get_status/1` prints it: no
  key, no picture, no audio, a partial line as its size.
  """
  @impl true
  def format_status(status) when is_map(status),
    do: Map.replace_lazy(status, :state, &printable/1)

  # -- the session's ops -----------------------------------------------------------

  defp event_op(%{phase: :over} = state, _event), do: {{:error, :provider_closed}, state}
  defp event_op(%{closing?: true} = state, _event), do: {{:error, :provider_closed}, state}

  defp event_op(%{phase: :connected} = state, %{type: "session.input_audio.append"} = event),
    do: {:ok, mic(state, Base.decode64!(event.audio))}

  defp event_op(%{phase: :connected} = state, event),
    do: write_answer(state, Protocol.send(event))

  defp event_op(%{session: nil} = state, %{type: "session.start", session: session})
       when is_map(session),
       do: {:ok, maybe_create(%{state | session: session})}

  defp event_op(state, %{type: "session.start"}), do: {{:error, :session_already_started}, state}
  defp event_op(state, _event), do: {{:error, :provider_not_connected}, state}

  defp picture_op(%{phase: :over} = state, _picture), do: state
  defp picture_op(%{closing?: true} = state, _picture), do: state
  defp picture_op(%{phase: :connected} = state, nil), do: write_op(state, Protocol.picture_off())

  defp picture_op(%{phase: :connected} = state, {jpeg, width, height}) do
    case Protocol.picture(jpeg, width, height) do
      {:ok, line} ->
        write_op(state, line)

      {:error, refusal} ->
        Logger.warning(
          "voice_live: a picture the WebRTC helper would refuse: #{inspect(refusal)}"
        )

        state
    end
  end

  defp picture_op(state, picture), do: %{state | picture: picture}

  # A helper that has written nothing yet may not lead its process group: its
  # port closing is its `close` (before `open`, it exits with no event).
  defp close_op(%{closing?: true} = state), do: state
  defp close_op(%{phase: :starting} = state), do: finish(%{state | closing?: true}, :closed)

  defp close_op(state) do
    state = %{state | closing?: true}
    state = if state.port, do: write_op(state, Protocol.close()), else: state
    arm(state, :exit)
  end

  # The microphone, by the engine's clock: what the helper holds is what was
  # sent past the time it has played, and a chunk that takes it past the
  # bound is dropped (the moduledoc's The microphone). The bound is under one
  # `audio` op's 16,384 bytes, so a chunk it takes is one op; an empty one is
  # dropped too.
  defp mic(state, pcm) do
    now = state.clock.()
    ends = max(state.mic_until, now) + div(byte_size(pcm), @mic_bytes_per_ms)

    case Protocol.audio(pcm) do
      {:ok, line} when ends - now <= @mic_hold_ms -> write_op(%{state | mic_until: ends}, line)
      {:ok, _ahead} -> drop_mic(state)
      {:error, {:invalid, :pcm}} -> drop_mic(state)
    end
  end

  defp drop_mic(state) do
    dropped = state.mic_dropped + 1

    if CallFrames.logged?(dropped),
      do:
        Logger.info(
          "voice_live: dropped microphone audio ahead of the WebRTC clock; #{dropped} so far"
        )

    %{state | mic_dropped: dropped}
  end

  defp log_mic_drops(%{mic_dropped: 0}), do: :ok

  defp log_mic_drops(state),
    do: Logger.info("voice_live: the WebRTC call dropped #{state.mic_dropped} microphone chunks")

  # -- the create ------------------------------------------------------------------

  defp maybe_create(%{phase: :offered, session: session, offer: offer} = state)
       when is_map(session) do
    request = create_request(state, session, offer)
    opts = [base_url: state.url, egress: state.egress]
    task = Task.async(fn -> OpenAILive.create_session(request, opts) end)
    arm(%{state | phase: :creating, create: task}, :create)
  end

  defp maybe_create(state), do: state

  # The session `session.start` would have opened, as the create carries it:
  # model, instructions, input and voice. WebRTC negotiates the audio format.
  defp create_request(state, session, offer) do
    %{
      api_key: state.api_key,
      model: session[:model],
      instructions: session[:instructions],
      input: Map.get(session, :input, []),
      voice: get_in(session, [:audio, :output, :voice]),
      sdp: offer
    }
  end

  defp created(%{phase: :creating} = state, {:ok, %{sdp: answer}}) do
    case Protocol.answer(answer) do
      {:ok, line} -> state |> write_op(line) |> Map.put(:phase, :answered) |> arm(:connect)
      {:error, _refusal} -> create_failed(state, :bad_answer)
    end
  end

  defp created(%{phase: :creating} = state, {:ok, _created}), do: create_failed(state, :no_answer)

  defp created(%{phase: :creating} = state, {:error, {:rejected, _status, vendor} = reason}) do
    if input_refused?(state.session, vendor),
      do: refused_input(state, vendor),
      else: create_failed(state, reason)
  end

  defp created(%{phase: :creating} = state, {:error, reason}), do: create_failed(state, reason)
  defp created(state, _result), do: state

  defp input_refused?(%{input: [_ | _]}, vendor),
    do: OpenAILiveClient.input_param?(Map.get(vendor, :param))

  defp input_refused?(_session, _vendor), do: false

  # OpenAI refused the chat the start carried (M56 §8). The session hears it
  # as the WebSocket's `error` event, by its field and code alone (OpenAI's
  # message may quote the chat), and starts again without the chat: its next
  # `session.start` makes the create again on the same offer.
  defp refused_input(state, vendor) do
    error =
      %{"type" => vendor.type, "code" => vendor.code, "param" => vendor.param}
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    tell(%{state | phase: :offered, session: nil}, {:openai_live_event, {:error, error}})
  end

  # No answer for the helper: it is closed, the call never connected.
  defp create_failed(state, reason),
    do: state |> write_op(Protocol.close()) |> fail({:create, reason})

  # -- the helper's lines ------------------------------------------------------------

  defp buffer(%{acc: :skip} = state, _chunk), do: state

  defp buffer(state, chunk) do
    acc = state.acc <> chunk

    if byte_size(acc) > Protocol.max_line_bytes(),
      do: crash(%{state | acc: :skip}, {:protocol_error, :line_too_long}),
      else: %{state | acc: acc}
  end

  defp line(%{acc: :skip} = state, _chunk), do: %{state | acc: ""}

  defp line(state, chunk) do
    text = state.acc <> chunk
    state = %{state | acc: ""}

    case Protocol.decode_event(text) do
      {:ok, event} -> event(state, event)
      {:error, reason} -> crash(state, {:protocol_error, reason})
    end
  end

  defp event(state, event) do
    if allowed?(state, event),
      do: apply_event(state, event),
      else: crash(state, {:protocol_error, {:unexpected, name(event), state.phase}})
  end

  defp name(event) when is_atom(event), do: event
  defp name(event) when is_tuple(event), do: elem(event, 0)

  # The protocol's order: `hello` first, `offer` once after `open`,
  # `connected` once after the answer, the connection's events after it,
  # `log` any time after `hello`, `failed` and `error` once, and nothing after
  # either.
  defp allowed?(%{phase: :over}, _event), do: false
  defp allowed?(state, {:hello, _helper}), do: state.phase == :starting
  defp allowed?(%{phase: :starting}, _event), do: false
  defp allowed?(_state, {:log, _level, _message}), do: true
  defp allowed?(_state, {:failed, _reason, _detail}), do: true
  defp allowed?(_state, {:error, _code, _message}), do: true
  defp allowed?(state, {:offer, _sdp}), do: state.phase == :opened
  defp allowed?(state, :connected), do: state.phase == :answered
  defp allowed?(state, _relayed), do: state.phase == :connected

  defp apply_event(state, {:hello, _helper}) do
    state = cancel(state, :hello)
    state |> write_op(open_line()) |> Map.put(:phase, :opened) |> arm(:offer)
  end

  defp apply_event(state, {:offer, sdp}) do
    %{cancel(state, :offer) | phase: :offered, offer: sdp} |> maybe_create()
  end

  defp apply_event(state, :connected) do
    state = %{cancel(state, :connect) | phase: :connected, mic_until: state.clock.()}
    show_waiting_picture(state)
  end

  defp apply_event(state, {:received, payload}) do
    case OpenAILiveClient.decode_server_event(payload) do
      {:ok, {:session_closed, _reason, _seconds} = decoded} ->
        tell(%{state | session_closed?: true}, {:openai_live_event, decoded})

      {:ok, decoded} ->
        tell(state, {:openai_live_event, decoded})

      {:error, reason} ->
        tell(state, {:openai_live_error, reason})
    end
  end

  defp apply_event(state, {:audio, pcm}),
    do: tell(state, {:openai_live_event, {:audio_delta, pcm}})

  defp apply_event(state, {:log, level, message}) do
    Logger.log(if(level == :warn, do: :warning, else: :info), "fermix-webrtc: #{clean(message)}")
    state
  end

  # OpenAI ended the session, and the channel closing after it is that end.
  defp apply_event(%{session_closed?: true} = state, {:failed, :channel_closed, _detail}),
    do: arm(%{state | phase: :over, closing?: true}, :exit)

  defp apply_event(state, {:failed, reason, detail}),
    do: fail(state, {:failed, reason, clean_detail(detail)})

  defp apply_event(state, {:error, code, message}),
    do: fail(state, {:helper_error, code, clean(message)})

  defp open_line do
    {:ok, line} = Protocol.open(true)
    line
  end

  defp show_waiting_picture(%{picture: nil} = state), do: state
  defp show_waiting_picture(state), do: picture_op(%{state | picture: nil}, state.picture)

  defp tell(state, message) do
    send(state.parent, message)
    state
  end

  defp clean(text), do: String.replace(text, ~r/[\x00-\x1F\x7F-\x9F]/u, " ")
  defp clean_detail(nil), do: nil
  defp clean_detail(detail), do: clean(detail)

  # -- ending ----------------------------------------------------------------------

  # A failure the helper reported or the create brought: the parent hears it
  # once, and the helper is given its 2 s to exit.
  defp fail(state, cause), do: arm(%{report(state, cause) | phase: :over}, :exit)

  # A helper off the protocol's terms: the parent hears it, and the helper is
  # ended at once.
  defp crash(state, detail) do
    state = report(state, {:crashed, detail})
    close_port(state.port)
    kill_group(state.os_pid)
    finish(%{state | port: nil}, :crashed)
  end

  defp report(%{told?: true} = state, _cause), do: state
  defp report(%{closing?: true} = state, _cause), do: %{state | told?: true}

  defp report(state, cause) do
    reason = if state.phase == :connected, do: :provider_disconnected, else: :provider_refused
    status = %{reason: reason, detail: sentence(cause)}
    %{tell(state, {:openai_live_disconnect, status}) | told?: true}
  end

  # The helper exited: as the protocol has it after `failed`, `close` or the
  # end of stdin (0), after `error` (1), or off its terms.
  defp exited(%{phase: :over} = state, 0), do: finish(state, :finished)
  defp exited(%{closing?: true} = state, 0), do: finish(state, :finished)

  defp exited(%{phase: :over, told?: true} = state, 1), do: finish(state, :finished)

  defp exited(state, status),
    do: finish(report(state, {:crashed, {:exited, status}}), :crashed)

  defp timer(state, kind, ref) do
    case state.timers do
      %{^kind => ^ref} -> expired(%{state | timers: Map.delete(state.timers, kind)}, kind)
      _stale -> state
    end
  end

  defp expired(state, :hello), do: crash(state, :no_hello)
  defp expired(state, :offer), do: crash(state, :no_offer)
  defp expired(state, :connect), do: crash(state, :no_connect)

  defp expired(%{create: %Task{} = task} = state, :create) do
    Task.shutdown(task, :brutal_kill)
    create_failed(%{state | create: nil}, :timeout)
  end

  defp expired(state, :exit) do
    close_port(state.port)
    kill_group(state.os_pid)
    finish(%{state | port: nil}, if(state.told?, do: :finished, else: :no_exit))
  end

  defp finish(state, why) do
    Enum.each(state.timers, fn {_kind, ref} -> :erlang.cancel_timer(ref) end)
    %{state | timers: %{}, phase: :over, down: why}
  end

  defp noreply(%{down: nil} = state), do: {:noreply, state}
  defp noreply(state), do: {:stop, :normal, answer_closers(state)}

  defp reply(answer, %{down: nil} = state), do: {:reply, answer, state}
  defp reply(answer, state), do: {:stop, :normal, answer, answer_closers(state)}

  # A `close/1` is answered once the helper is gone: it exited, or its group
  # was killed.
  defp answer_closers(state) do
    Enum.each(state.closers, &GenServer.reply(&1, :ok))
    %{state | closers: []}
  end

  # -- sentences ---------------------------------------------------------------------

  @failed_sentences %{
    answer_refused: "The WebRTC helper could not use OpenAI's answer to its offer.",
    connect_timeout: "The WebRTC connection to OpenAI did not come up within 10 seconds.",
    ice_failed:
      "No network path to OpenAI's media servers answered within 8 seconds; " <>
        "the network may not carry UDP to them.",
    dtls_failed: "The secure handshake of the WebRTC connection to OpenAI failed.",
    channel_closed: "The WebRTC connection's event channel to OpenAI closed.",
    connection_lost: "Nothing arrived from OpenAI for 8 seconds: the WebRTC connection was lost.",
    bad_event: "OpenAI sent an event the WebRTC helper could not carry.",
    encoder_failed: "The Mac could not encode the picture for the voice.",
    audio_codec_failed: "The call's audio could not be encoded or decoded."
  }

  @doc """
  The sentence an end is reported with, one of its own for each: a helper
  `failed` reason (`{:failed, reason, detail}`), its `error`
  (`{:helper_error, code, message}`), a crash (`{:crashed, detail}`) and the
  create's end (`{:create, reason}`, OpenAI's own words for a refusal).
  """
  @spec sentence(term()) :: String.t()
  def sentence({:failed, reason, nil}), do: Map.fetch!(@failed_sentences, reason)

  def sentence({:failed, reason, detail}),
    do: "#{Map.fetch!(@failed_sentences, reason)} (#{detail})"

  def sentence({:helper_error, :bad_request, message}),
    do: with_words("The WebRTC helper refused a request from Fermix.", message)

  def sentence({:helper_error, :internal, message}),
    do: with_words("The WebRTC helper failed.", message)

  def sentence({:create, {:rejected, status, vendor}}),
    do: with_words("OpenAI refused the call's session (HTTP #{status}).", vendor_words(vendor))

  def sentence({:create, {:not_sent, reason}}),
    do: with_words("The call's session request never reached OpenAI.", describe(reason))

  def sentence({:create, {:unknown, reason}}),
    do: with_words("OpenAI's answer to the call's session request was lost.", describe(reason))

  def sentence({:create, :timeout}),
    do: "OpenAI did not answer the call's session request within 10 seconds."

  def sentence({:create, :no_answer}),
    do: "OpenAI started the call's session but sent no answer to the WebRTC offer."

  def sentence({:create, :bad_answer}),
    do: "OpenAI's answer to the WebRTC offer is not one the helper can take."

  def sentence({:create, {:create_crashed, reason}}),
    do: with_words("The call's session request failed inside Fermix.", describe(reason))

  def sentence({:crashed, :no_hello}), do: "The WebRTC helper did not start within 10 seconds."
  def sentence({:crashed, :no_offer}), do: "The WebRTC helper made no offer within 5 seconds."

  def sentence({:crashed, :no_connect}),
    do: "The WebRTC helper neither connected nor failed within 10 seconds of OpenAI's answer."

  def sentence({:crashed, {:exited, status}}),
    do: "The WebRTC helper stopped unexpectedly (exit status #{status})."

  def sentence({:crashed, {:port_closed, _reason}}),
    do: "The WebRTC helper's control channel closed unexpectedly."

  def sentence({:crashed, {:protocol_error, reason}}),
    do: "The WebRTC helper broke its protocol (#{describe(reason)})."

  def sentence({:crashed, :not_reading}), do: "The WebRTC helper stopped reading from Fermix."

  defp with_words(sentence, nil), do: sentence
  defp with_words(sentence, ""), do: sentence
  defp with_words(sentence, words), do: "#{sentence} #{words}"

  defp vendor_words(%{message: message}) when is_binary(message), do: message
  defp vendor_words(%{code: code}) when is_binary(code), do: code
  defp vendor_words(%{type: type}) when is_binary(type), do: type
  defp vendor_words(_vendor), do: nil

  defp describe(reason), do: inspect(reason, limit: 5, printable_limit: 200)

  # -- writes ------------------------------------------------------------------------

  # An op the session hears the outcome of, and one it does not. A port too
  # busy to take a line (`@port_busy_high` queued) holds a helper that
  # stopped reading.
  defp write_answer(state, {:ok, line}) do
    case write(state.port, line) do
      :ok -> {:ok, state}
      :closed -> {{:error, :provider_closed}, state}
      :busy -> {{:error, :provider_closed}, crash(state, :not_reading)}
    end
  end

  defp write_answer(state, {:error, refusal}), do: {{:error, refusal}, state}

  defp write_op(%{port: nil} = state, _line), do: state

  defp write_op(state, line) do
    case write(state.port, line) do
      :busy -> crash(state, :not_reading)
      _written_or_closed -> state
    end
  end

  defp write(port, line) do
    if Port.command(port, line, [:nosuspend]), do: :ok, else: :busy
  rescue
    ArgumentError -> :closed
  end

  # -- timers ------------------------------------------------------------------------

  defp arm(%{timers: timers} = state, kind) when is_map_key(timers, kind), do: state
  defp arm(%{down: down} = state, _kind) when not is_nil(down), do: state

  defp arm(state, kind) do
    ref = :erlang.start_timer(Map.fetch!(state.timeouts, kind), self(), kind)
    %{state | timers: Map.put(state.timers, kind, ref)}
  end

  defp cancel(state, kind) do
    case Map.pop(state.timers, kind) do
      {nil, _timers} ->
        state

      {ref, timers} ->
        :erlang.cancel_timer(ref)
        %{state | timers: timers}
    end
  end

  # -- the process -------------------------------------------------------------------

  defp new_state(parent, port, os_pid, config, clock) do
    Map.merge(config, %{
      parent: parent,
      port: port,
      os_pid: os_pid,
      clock: clock,
      acc: "",
      phase: :starting,
      session: nil,
      offer: nil,
      create: nil,
      picture: nil,
      mic_until: 0,
      mic_dropped: 0,
      session_closed?: false,
      closing?: false,
      closers: [],
      told?: false,
      timers: %{},
      down: nil
    })
  end

  defp plan(opts) do
    binary_path = Keyword.get_lazy(opts, :binary_path, &default_binary_path/0)
    os_type = Keyword.get_lazy(opts, :os_type, &:os.type/0)
    shim_path = Keyword.get_lazy(opts, :shim_path, &disclaim_shim_path/0)

    if File.regular?(binary_path),
      do: PhoneLeg.spawn_plan(binary_path, os_type, shim_path),
      else: {:error, :helper_missing}
  end

  defp timeouts(opts) do
    %{
      hello: timeout!(opts, :hello_timeout_ms, @hello_timeout_ms),
      offer: timeout!(opts, :offer_timeout_ms, @offer_timeout_ms),
      create: timeout!(opts, :create_timeout_ms, @create_timeout_ms),
      connect: timeout!(opts, :connect_timeout_ms, @connect_timeout_ms),
      exit: timeout!(opts, :exit_grace_ms, @exit_grace_ms)
    }
  end

  defp timeout!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      ms when is_integer(ms) and ms > 0 -> ms
      other -> raise ArgumentError, "#{key} must be a positive integer, not #{inspect(other)}"
    end
  end

  defp clock(opts) do
    case Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end) do
      clock when is_function(clock, 0) -> clock
      other -> raise ArgumentError, ":clock must be a 0-arity function, not #{inspect(other)}"
    end
  end

  # The key the WebSocket client would send, from its `Authorization` header.
  defp bearer_key(headers) when is_list(headers) do
    case Enum.find(headers, fn {name, _value} -> String.downcase(name) == "authorization" end) do
      {_name, "Bearer " <> key} when key != "" -> {:ok, key}
      _none -> {:error, :no_api_key}
    end
  end

  defp open_port(executable, args) do
    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        {:line, Protocol.max_line_bytes()},
        {:busy_limits_port, {@port_busy_low, @port_busy_high}},
        :use_stdio,
        :exit_status,
        :hide,
        {:args, args},
        {:env, unset_environment()}
      ])

    {:ok, port, os_pid(port)}
  rescue
    error in ErlangError -> {:error, {:spawn_failed, error.original}}
    ArgumentError -> {:error, {:spawn_failed, :badarg}}
  end

  defp os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} -> os_pid
      nil -> nil
    end
  end

  # The helper needs nothing from the daemon's environment, which may carry
  # secrets, so every inherited variable is unset for it.
  defp unset_environment do
    Enum.map(System.get_env(), fn {name, _value} -> {String.to_charlist(name), false} end)
  end

  defp close_port(nil), do: :ok

  defp close_port(port) do
    Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp kill_group(nil), do: :ok
  defp kill_group(os_pid), do: ProcessGroup.signal(os_pid, :sigkill)

  defp disclaim_shim_path do
    path = Application.app_dir(:fermix_nif, "priv/disclaim")
    if File.regular?(path), do: path, else: nil
  end

  defp printable(state) when is_map(state) do
    acc = if is_binary(state.acc), do: {:bytes, byte_size(state.acc)}, else: state.acc
    picture = if is_tuple(state.picture), do: :waiting, else: state.picture
    %{state | api_key: :redacted, acc: acc, picture: picture, session: :held, offer: :held}
  end
end
