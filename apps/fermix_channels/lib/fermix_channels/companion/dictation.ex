defmodule FermixChannels.Companion.Dictation do
  @moduledoc """
  One live dictation of a companion connection (protocol version 9): sound in,
  the words heard so far out, and always an end.

  The connection starts it, passes sound on (`audio/2`) and writes what it is
  sent; everything that has to do with the provider happens here or further
  out, so the chat never waits for a provider. The words do pass through the
  connection, so they wait while it reads and writes a page of the chat's,
  which is milliseconds:

    * this process decodes the sound, counts it, and joins the words
      (`FermixCore.Transcription.LiveText`). It never waits on anything;
    * the provider's socket, the resampling and the provider's own encoding are
      the stream session's (`FermixCore.Transcription.open_live/2`), a process
      of its own that a task opens, since opening one can take twenty-five
      seconds.

  ## What it sends the connection

  `{:companion_dictation, pid, event}`, `event` being the wire event, ready to
  be written: `dictation_started` first, once the chosen provider is known to
  be set up and before anything is connected, then `dictation_text`, then
  `dictation_ended`, after which this process is gone. The connection answers
  each `dictation_text` it has written with `written/1`; until then a newer
  text replaces the one waiting here, so a client that reads slowly holds back
  at most one. The last words always go before the end.

  ## Before the dictation

  A client can say that a dictation may be near (protocol version 10), and the
  connection then starts this process with no dictation yet (`prepare/1`). It
  opens the provider's stream for it at once, where the provider's can wait
  (`FermixCore.Transcription.StreamSession`, under a stream that waits), and
  `begin/2` makes it the dictation it is from then on: the same events, bounds
  and end, with the stream already there or on its way. Until then it sends the
  connection nothing, and no sound is asked for.

  A stream opened early is let go when it is `EarlyStream.max_age_ms/0` old,
  five minutes after the last `prepare`, on `release/1`, and with the
  connection. One that is let go, or lost, is opened again only at the next
  `prepare`: this process stays without one, and a `begin/2` then opens its
  stream as `start/2` does. So does one that finds the early stream unfit
  (`EarlyStream.fit?/3`), which it lets go, and one that took a stream still
  being opened which then never came: it opens its own, once, and holds the
  sound meanwhile, so nobody is worse off for having been prepared. Settings are
  read at every `prepare` and at the start, and only a digest of them is kept.

  The connection is told of none of this. The first stream that fails is one
  line in the log, and the ones after it none, until one works again, which is
  a line too, or this process has its dictation.

  ## What is bounded

    * Sound the session has not taken yet (`:transcript_audio_taken`), what is
      held while the provider is being connected included: 960,000 bytes, 30
      seconds of it, the most a session holds for its socket. More ends the
      dictation `provider_unreachable`; none is dropped without a word.
    * All the sound: ten minutes. What fits is still transcribed, and then the
      dictation ends with `limit`.
    * The text: what one `dictation_text` holds. A longer one is not sent, and
      the dictation ends with `limit`.
    * Silence on the wire: 15 seconds with no sound and no `finish/1` ends it
      `interrupted`.

  It is started unlinked and watches its connection: when that is gone, so is
  this, and the stream session with it. What was said and what was heard are in
  no log line and no crash report.
  """

  use GenServer, restart: :temporary

  require Logger

  alias FermixChannels.Companion.DictationEnd
  alias FermixChannels.Companion.EarlyStream
  alias FermixCore.Companion.Protocol
  alias FermixCore.Transcription
  alias FermixCore.Transcription.LiveText
  alias FermixCore.Transcription.Outbox
  alias FermixCore.Transcription.Registry
  alias FermixCore.Transcription.StreamSession
  alias FermixCore.Transcription.Support

  # Ten minutes of s16le/16 kHz/mono PCM.
  @max_audio_bytes 10 * 60 * 32_000
  @silence_ms 15_000
  # How long a stream opened early is kept with nobody asking for it again.
  @unasked_ms 5 * 60_000

  # What a provider's code for an error looks like, and its words do not.
  @code ~r/\A[a-z0-9_.]{1,64}\z/

  # A crash report prints what the function that failed was called with, and
  # `format_status/1` is not asked about that. So the state shows none of it.
  @derive {Inspect, only: [:id, :provider, :closing]}
  @enforce_keys [:id, :connection, :connection_ref, :stream_opts, :task_supervisor] ++
                  [:max_audio_bytes, :silence_ms, :now, :heard]
  defstruct @enforce_keys ++
              [
                # Before the dictation, while `id` is nil: what is known of the
                # stream opened for it, which is kept until that has its
                # dictation; the deadlines that let it go, by name; and whether
                # the last one failed.
                early: nil,
                keeping: %{},
                failing?: false,
                provider: nil,
                # The task that opens the stream, then the stream.
                opening: nil,
                session: nil,
                session_ref: nil,
                # Why a stream failed that the task has not handed over yet.
                stillborn: %{},
                # Sound: what waits for the stream, newest first; what the
                # stream has not taken yet, what waits included; and all of it.
                held: [],
                untaken_bytes: 0,
                audio_bytes: 0,
                # Why no more sound is taken, once that is so: what the end
                # will say.
                closing: nil,
                silence: nil,
                text: "",
                # Whether the connection still has a text to write, and whether
                # a newer one waits here for that.
                writing?: false,
                unsent?: false
              ]

  @doc """
  Starts dictation `id` for the calling connection.

  `opts` are a test's seams: `:max_audio_bytes`, `:silence_ms`,
  `:task_supervisor`, `:now`, the clock a stream opened early is judged by, and
  `:stream`, what `Transcription.open_live/2` takes.
  """
  @spec start(String.t(), keyword()) :: GenServer.on_start()
  def start(id, opts) when is_binary(id) and is_list(opts),
    do: GenServer.start(__MODULE__, {self(), id, opts})

  @doc "Starts one for the calling connection that has no dictation yet. `opts` are `start/2`'s."
  @spec prepare(keyword()) :: GenServer.on_start()
  def prepare(opts) when is_list(opts), do: GenServer.start(__MODULE__, {self(), nil, opts})

  @doc "A dictation may still be near. Only for one that has none yet, as are the next two."
  @spec prepare_again(pid()) :: :ok
  def prepare_again(dictation) when is_pid(dictation), do: GenServer.cast(dictation, :prepare)

  @doc "None is near any more: what was opened for it is let go, and the process stays."
  @spec release(pid()) :: :ok
  def release(dictation) when is_pid(dictation), do: GenServer.cast(dictation, :release)

  @doc "Dictation `id` starts, as if by `start/2`, on the stream opened for it if that is fit."
  @spec begin(pid(), String.t()) :: :ok
  def begin(dictation, id) when is_pid(dictation) and is_binary(id),
    do: GenServer.cast(dictation, {:begin, id})

  @doc "More sound, as the client sent it: PCM in base64, already validated."
  @spec audio(pid(), String.t()) :: :ok
  def audio(dictation, encoded) when is_pid(dictation) and is_binary(encoded),
    do: GenServer.cast(dictation, {:audio, encoded})

  @doc "There is no more sound: the last words follow, then the end."
  @spec finish(pid()) :: :ok
  def finish(dictation) when is_pid(dictation), do: GenServer.cast(dictation, :finish)

  @doc "Nothing more is wanted. It is gone, saying nothing."
  @spec cancel(pid()) :: :ok
  def cancel(dictation) when is_pid(dictation), do: GenServer.cast(dictation, :cancel)

  @doc "The connection has written the `dictation_text` it was sent."
  @spec written(pid()) :: :ok
  def written(dictation) when is_pid(dictation), do: GenServer.cast(dictation, :written)

  @impl true
  def init({connection, id, opts}) do
    Process.flag(:sensitive, true)

    state = %__MODULE__{
      id: id,
      connection: connection,
      connection_ref: Process.monitor(connection),
      stream_opts: Keyword.get(opts, :stream, []),
      task_supervisor: Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor),
      max_audio_bytes: Keyword.get(opts, :max_audio_bytes, @max_audio_bytes),
      silence_ms: Keyword.get(opts, :silence_ms, @silence_ms),
      now: Keyword.get(opts, :now, fn -> System.os_time(:millisecond) end),
      heard: LiveText.new()
    }

    {:ok, state, {:continue, if(id, do: :start, else: :prepare)}}
  end

  @impl true
  def handle_continue(:start, state), do: start(state)
  def handle_continue(:prepare, state), do: {:noreply, prepared(state)}

  @impl true
  def handle_cast({:audio, encoded}, %{closing: nil} = state) do
    pcm = Base.decode64!(encoded)
    room = state.max_audio_bytes - state.audio_bytes

    if byte_size(pcm) > room,
      do: state |> take(binary_part(pcm, 0, room)) |> close({:limit, :sound}) |> bounded(),
      else: state |> take(pcm) |> listen() |> bounded()
  end

  def handle_cast({:audio, _late}, state), do: {:noreply, state}
  def handle_cast(:finish, %{closing: nil} = state), do: {:noreply, close(state, :done)}
  def handle_cast(:finish, state), do: {:noreply, state}
  def handle_cast(:written, state), do: {:noreply, wrote(state)}
  def handle_cast(:cancel, state), do: {:stop, :normal, state}
  def handle_cast(:prepare, %{id: nil} = state), do: {:noreply, prepared(state)}
  def handle_cast(:release, %{id: nil} = state), do: {:noreply, let_go(state)}
  def handle_cast({:begin, id}, %{id: nil} = state), do: start(%{state | id: id})

  @impl true
  def handle_info({opening, opened}, %{opening: opening} = state) when is_reference(opening) do
    Process.demonitor(opening, [:flush])
    opened(opened, %{state | opening: nil})
  end

  # Let go while it was being opened, so it is ended now that it can be.
  def handle_info({unwanted, opened}, state) when is_reference(unwanted) do
    Process.demonitor(unwanted, [:flush])
    with {:ok, session} <- opened, do: StreamSession.release(session)
    {:noreply, state}
  end

  def handle_info({:transcript_segment, _session, segment}, state), do: heard(segment, state)

  def handle_info({:transcript_audio_taken, _session, bytes}, state),
    do: {:noreply, %{state | untaken_bytes: state.untaken_bytes - bytes}}

  def handle_info({:transcript_stream_closed, _session, _summary}, state),
    do: over(state, state.closing || {:failed, state.provider}, :closed)

  def handle_info({:transcript_stream_error, session, reason}, %{session: session} = state),
    do: stream_failed(state, reason)

  # One that failed before the task handed it over, which says whose it is; or
  # the last word of one that was let go, which nobody asks for.
  def handle_info({:transcript_stream_error, session, reason}, state),
    do: {:noreply, %{state | stillborn: Map.put(state.stillborn, session, reason)}}

  def handle_info({:transcript_stream_alive, session}, %{session: session, id: nil} = state),
    do: {:noreply, alive(state)}

  def handle_info({:let_go, name, token}, state) do
    case state.keeping do
      %{^name => {^token, _timer}} -> {:noreply, let_go(state)}
      _overtaken -> {:noreply, state}
    end
  end

  def handle_info({:silence, token}, %{silence: {token, _timer}} = state),
    do: over(state, :silent, :silence)

  # A timer that sound or the end of it overtook.
  def handle_info({:silence, _overtaken}, state), do: {:noreply, state}

  # Nobody is left to tell.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{connection_ref: ref} = state),
    do: {:stop, :normal, state}

  # The stream, or the task opening it, is gone without having said why.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when ref in [state.opening, state.session_ref],
      do: stream_failed(state, :stream_crashed)

  def handle_info(_message, state), do: {:noreply, state}

  # A crash report shows nothing that was said.
  @impl true
  def format_status(status), do: Support.private_status(status)

  defp start(state) do
    case Transcription.live_backend(state.stream_opts) do
      {:ok, {name, module}} -> {:noreply, state |> started(name) |> connect(module) |> listen()}
      {:error, unready} -> over(state, unready(unready), :unready)
    end
  end

  # On the stream opened early if it is fit, there or still on its way
  # (`opened/2`), and on one of its own if not.
  defp connect(state, module) do
    state =
      if fit?(state, live_settings(state, module)), do: stop_keeping(state), else: let_go(state)

    cond do
      is_nil(state.early) -> open(state, module, [])
      state.session -> hand_over(state)
      true -> state
    end
  end

  # Before the dictation.

  defp prepared(state) do
    with {:ok, {name, module}} <- Transcription.live_backend(state.stream_opts),
         {:ok, _digest} = settings <- live_settings(state, module) do
      state |> kept_or_opened(name, module, settings) |> keep(:unasked, @unasked_ms)
    else
      _nothing_that_can_wait -> let_go(state)
    end
  end

  defp kept_or_opened(state, name, module, settings) do
    if fit?(state, settings),
      do: state,
      else: state |> let_go() |> open_early(name, module, settings)
  end

  defp open_early(state, name, module, {:ok, settings}) do
    early = EarlyStream.new(Registry.label(name), settings, state.now.())

    %{open(state, module, wait?: true) | early: early}
    |> keep(:too_old, EarlyStream.max_age_ms())
  end

  defp live_settings(state, module), do: Transcription.live_settings(module, state.stream_opts)

  defp fit?(%{early: nil}, _settings), do: false
  defp fit?(_state, :none), do: false

  defp fit?(state, {:ok, settings}),
    do: EarlyStream.fit?(state.early, settings, state.now.())

  # Each deadline is one timer, armed again by what puts it off.
  defp keep(state, name, ms) do
    case state.keeping do
      %{^name => {_token, timer}} -> Process.cancel_timer(timer)
      _not_armed -> :ok
    end

    token = make_ref()
    armed = {token, Process.send_after(self(), {:let_go, name, token}, ms)}
    %{state | keeping: Map.put(state.keeping, name, armed)}
  end

  defp stop_keeping(state) do
    for {_name, {_token, timer}} <- state.keeping, do: Process.cancel_timer(timer)
    %{state | keeping: %{}}
  end

  # What it may still say is not heard: it is no longer `session`, nor `opening`.
  defp let_go(state) do
    if state.session, do: Process.demonitor(state.session_ref, [:flush])
    if state.session, do: StreamSession.release(state.session)
    %{stop_keeping(state) | early: nil, opening: nil, session: nil, session_ref: nil}
  end

  # However long that took, the line is there now, and the first ping is not due
  # for a while.
  defp connected(state),
    do: %{state | early: EarlyStream.alive(state.early, state.now.())}

  # The provider has answered, which is more than having been connected to: a
  # key it does not accept is refused inside the connection.
  defp alive(state) do
    if state.failing?, do: Logger.info("dictation's early connection works again")
    %{state | early: EarlyStream.alive(state.early, state.now.()), failing?: false}
  end

  defp early_failed(state, reason) do
    if not state.failing? do
      Logger.info(
        "dictation's early connection failed: #{StreamSession.failure(reason)} " <>
          "(#{cause(reason)}), provider: #{state.early.provider}"
      )
    end

    let_go(%{state | failing?: true})
  end

  defp started(state, name) do
    provider = Registry.label(name)
    tell(state, %{"t" => "dictation_started", "provider" => provider})
    %{state | provider: provider}
  end

  # The task outlives this process if it has to: a stream opened for a
  # dictation that is gone ends by itself.
  defp open(state, module, how) do
    dictation = self()
    opts = Keyword.merge(state.stream_opts, [backend: module, session_id: session_id()] ++ how)
    open = fn -> Transcription.open_live(dictation, opts) end
    %Task{ref: opening} = Task.Supervisor.async_nolink(state.task_supervisor, open)
    %{state | opening: opening, stillborn: %{}}
  end

  # The prefix is what a trace knows a live dictation by.
  defp session_id,
    do: "live_dictation_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  defp opened({:ok, session}, %{stillborn: stillborn} = state)
       when is_map_key(stillborn, session),
       do: stream_failed(state, stillborn[session])

  defp opened({:ok, session}, state) do
    state = %{state | session: session, session_ref: Process.monitor(session)}
    {:noreply, if(state.id, do: hand_over(state), else: connected(state))}
  end

  defp opened({:error, reason}, state), do: stream_failed(state, reason)

  # The stream has its dictation: it is told so if it waited, and what was said
  # meanwhile goes into it.
  defp hand_over(%{session: session} = state) do
    if state.early, do: StreamSession.begin(session)
    for pcm <- Enum.reverse(state.held), do: StreamSession.push_pcm(session, pcm)
    if state.closing, do: StreamSession.finish(session)
    %{state | early: nil, held: []}
  end

  # Sound.

  defp take(state, ""), do: state

  defp take(state, pcm) do
    size = byte_size(pcm)
    if state.session, do: StreamSession.push_pcm(state.session, pcm)

    %{
      state
      | held: if(state.session, do: [], else: [pcm | state.held]),
        untaken_bytes: state.untaken_bytes + size,
        audio_bytes: state.audio_bytes + size
    }
  end

  defp bounded(state) do
    if state.untaken_bytes > Outbox.buffer_max_bytes(),
      do: over(state, {behind(state), state.provider}, :audio_backlog),
      else: {:noreply, state}
  end

  defp behind(%{session: nil}), do: :unreachable
  defp behind(_connected), do: :lost

  # One deadline, armed again by each sound.
  defp listen(state) do
    state = hear_no_more(state)
    token = make_ref()
    %{state | silence: {token, Process.send_after(self(), {:silence, token}, state.silence_ms)}}
  end

  defp hear_no_more(%{silence: nil} = state), do: state

  defp hear_no_more(%{silence: {_token, timer}} = state) do
    Process.cancel_timer(timer)
    %{state | silence: nil}
  end

  # No more sound is taken. The stream is told once there is one (`opened/2`),
  # and its closing is the end.
  defp close(state, why) do
    if state.session, do: StreamSession.finish(state.session)
    %{hear_no_more(state) | closing: why}
  end

  # Words.

  defp heard(segment, state) do
    heard = LiveText.put(state.heard, segment)
    text = LiveText.text(heard)

    if byte_size(text) > Protocol.max_dictation_text_bytes(),
      do: over(state, {:limit, :text}, :text_limit),
      else: {:noreply, show(%{state | heard: heard}, text)}
  end

  defp show(%{text: text} = state, text), do: state
  defp show(%{writing?: true} = state, text), do: %{state | text: text, unsent?: true}
  defp show(state, text), do: send_text(%{state | text: text})

  defp wrote(%{unsent?: true} = state), do: send_text(state)
  defp wrote(state), do: %{state | writing?: false}

  defp send_text(state) do
    tell(state, %{"t" => "dictation_text", "text" => state.text})
    %{state | writing?: true, unsent?: false}
  end

  # The end.

  defp unready({:not_configured, name}), do: {:not_configured, Registry.label(name), other()}
  defp unready({:not_installed, _name}), do: :not_installed
  defp unready({:no_build, _name}), do: {:no_build, other()}
  defp unready({:not_live, _name}), do: {:not_live, other()}
  defp unready(:no_backend), do: {:no_provider, other()}

  # A provider that could dictate as this home is set up, to be offered.
  defp other do
    case Transcription.live_ready_backends() do
      [{name, _module} | _rest] -> Registry.label(name)
      [] -> nil
    end
  end

  defp stream_failed(%{id: nil} = state, reason), do: {:noreply, early_failed(state, reason)}

  # The dictation had taken a stream that was still being opened, and there is
  # none. It opens its own, as it would have at the click.
  defp stream_failed(%{early: %EarlyStream{settings: {module, _digest}}} = state, reason),
    do: {:noreply, state |> early_failed(reason) |> open(module, [])}

  defp stream_failed(state, {:ws_start_failed, :proxy_unsupported_transport}),
    do: over(state, {:proxied, state.provider}, :proxy)

  defp stream_failed(state, reason),
    do: over(state, {StreamSession.failure(reason), state.provider}, cause(reason))

  # The kind of a failure, and the provider's code for it when it has one, which
  # is all that says what is wrong with an account. Never the provider's words.
  defp cause(reason) when is_atom(reason), do: reason

  defp cause({kind, code})
       when kind in [:refused, :no_credit, :no_access, :vendor_error] and is_binary(code),
       do: if(code =~ @code, do: "#{kind}: #{code}", else: kind)

  defp cause(reason) when is_tuple(reason) and is_atom(elem(reason, 0)), do: elem(reason, 0)
  defp cause(_reason), do: :other

  defp over(state, why, cause) do
    state = if state.unsent?, do: send_text(state), else: state
    %{"reason" => reason} = event = DictationEnd.event(state.id, why)

    Logger.info(
      "live dictation over: #{reason} (#{cause}), provider: #{state.provider || "none"}"
    )

    tell(state, event)
    {:stop, :normal, state}
  end

  defp tell(state, event) do
    send(
      state.connection,
      {:companion_dictation, self(), Map.put(event, "dictation_id", state.id)}
    )
  end
end
