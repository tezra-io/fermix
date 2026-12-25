defmodule FermixCore.Transcription.XAIStream do
  @moduledoc """
  Native SpaceXAI (xAI) streaming session: s16le/16 kHz/mono PCM in over one
  WebSocket, finalized segments out, per the
  `FermixCore.Transcription.StreamSession` contract.

  Wire shape taken from xAI's streaming speech-to-text reference
  (https://docs.x.ai/developers/model-capabilities/audio/speech-to-text,
  retrieved 2026-08-17) and from real streams (2026-12-24), which pin the three
  things this codec needs: the connection is configured entirely by query
  parameters (`encoding=pcm`, `sample_rate`, `channels`, `interim_results`) with
  no setup message, the upgrade authenticates with `Authorization: Bearer
  <key>`, and the server events are `transcript.created`, `transcript.partial` (`text`, `is_final`,
  `speech_final`, `start`, `duration`, `words`), `transcript.done` and `error`.
  The endpoint is modelless — `"grok-stt"` is a telemetry label only.

  `transcript.created` is a readiness signal the docs require waiting on before
  sending audio, so pushed PCM is held in the same bounded buffer a reconnect
  uses and flushed the moment it arrives. `finish/1` sends `audio.done`; the
  server then flushes and closes, and the session ends on `transcript.done` or
  the close, whichever lands first. A `transcript.done` before xAI was told that
  was all is no clean end. A drain the socket does not survive — a
  crash, a cut connection — ends as `{:drain_interrupted, status}`: the tail
  xAI had not sent yet is lost, and a lost tail must never be reported as a
  clean close.

  Caps: `@max_reconnects` reconnects per stream lifetime,
  `FermixCore.Transcription.Outbox`'s buffer of held audio (overflow dropped,
  logged once, counted), its in-flight window of audio cast to the socket and
  not yet acknowledged, and `@max_malformed_frames` undecodable frames before
  `{:protocol_error, detail}`. Sends are casts, so without that window a server
  that stopped draining would queue every later chunk in the socket's mailbox
  unbounded; a window still full after `Timeouts.transcription_ws_send_stall/0`
  means the socket is wedged inside a send, and it is killed so the reconnect
  can run. A vendor `error` event fails the stream immediately, carrying xAI's
  own words — retrying past a refusal would only hide it.

  Timestamps are stream-absolute across a reconnect via an `offset_ms` base
  advanced by the audio actually sent, with the same imprecision (and the same
  cap bounds) as the Deepgram session: held audio a dropped connection never
  sent is not counted, and audio in flight when a wedged socket is killed was
  counted but never delivered.

  xAI sends an utterance in pieces of some seconds, each final, and once the
  speaker stops, the whole of it again (`speech_final`), from where its first
  piece started. A single word comes twice too. The pieces are the segments, as
  they are closer to who was speaking when, and of the whole only what no piece
  had is one more.

  With `live?: true` the connection asks for interim results too, and words go
  out in three states: a guess, a piece whose words are locked, and the
  utterance, whole. `FermixCore.Transcription.LiveTail` is what keeps that
  repeat from doubling a word. A live stream is someone's own speech on its way
  to a message box, so what xAI said is in no log line, no trace and no crash
  report.
  """

  use GenServer

  require Logger

  alias FermixCore.Timeouts
  alias FermixCore.Transcription.LiveTail
  alias FermixCore.Transcription.Outbox
  alias FermixCore.Transcription.Segment
  alias FermixCore.Transcription.Support
  alias FermixCore.Transcription.WsSocket
  alias FermixCore.Transcription.XAI

  @base_url "wss://api.x.ai/v1/stt"
  @provider :xai
  @sample_rate 16_000

  @max_reconnects 3
  @reconnect_delay_ms 250
  @max_malformed_frames 5
  @stream_preview_chars 500

  @doc """
  Starts an xAI streaming session and returns its pid, connected and ready to
  accept audio. Unlinked — the session is consumer-owned.
  """
  @spec open(pid(), String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def open(consumer, api_key, opts)
      when is_pid(consumer) and is_binary(api_key) and is_list(opts) do
    GenServer.start(__MODULE__, {consumer, api_key, opts})
  end

  @doc """
  The streaming URL. No `model` parameter — the endpoint runs a single fixed
  model; `encoding=pcm` is xAI's spelling for signed 16-bit little-endian.
  `live?` asks for words before they are final.
  """
  @spec url(boolean()) :: String.t()
  def url(live? \\ false) when is_boolean(live?) do
    @base_url <>
      "?encoding=pcm&sample_rate=#{@sample_rate}&channels=1&interim_results=#{live?}"
  end

  @doc "The upgrade headers: xAI's API key as a bearer token (Grok OAuth is not accepted here)."
  @spec headers(String.t()) :: [{String.t(), String.t()}]
  def headers(api_key) when is_binary(api_key), do: [{"Authorization", "Bearer #{api_key}"}]

  @doc "The control frame that tells xAI no more audio is coming."
  @spec done_frame() :: String.t()
  def done_frame, do: ~s({"type":"audio.done"})

  @doc """
  Decodes one text frame against the stream-absolute `offset_ms` base.

  A final `transcript.partial` with text becomes a segment, or the utterance
  that repeats the segments before it; `transcript.created` reports readiness;
  `transcript.done` ends the drain (its `text` came empty, and says nothing the
  segments did not); an `error` event carries the vendor's own message out;
  anything undecodable or unexpectedly shaped is reported for the malformed-frame
  cap.
  """
  @spec decode_frame(binary(), non_neg_integer()) ::
          {:segment | :utterance, Segment.t()}
          | :ready
          | :done
          | :ignore
          | {:error, {:malformed, String.t()} | {:vendor, String.t()}}
  def decode_frame(payload, offset_ms) when is_binary(payload) and is_integer(offset_ms) do
    case Jason.decode(payload) do
      {:ok, %{} = event} -> decode_event(event, offset_ms, payload)
      {:ok, _other} -> {:error, {:malformed, preview(payload)}}
      {:error, _reason} -> {:error, {:malformed, preview(payload)}}
    end
  end

  @doc """
  Decodes one text frame of a live stream: a `transcript.partial` is its words
  and how settled they are, and every other frame is `decode_frame/2`'s.
  """
  @spec decode_live_frame(binary(), non_neg_integer()) ::
          {:live, LiveTail.kind(), Segment.t()}
          | :ready
          | :done
          | :ignore
          | {:error, {:malformed, String.t()} | {:vendor, String.t()}}
  def decode_live_frame(payload, offset_ms) when is_binary(payload) and is_integer(offset_ms) do
    case Jason.decode(payload) do
      {:ok, %{"type" => "transcript.partial"} = event} -> live_event(event, offset_ms, payload)
      _other -> decode_frame(payload, offset_ms)
    end
  end

  defp live_event(
         %{"is_final" => final?, "text" => text, "start" => start, "duration" => duration} =
           event,
         offset_ms,
         _payload
       )
       when is_boolean(final?) and is_binary(text) and is_number(start) and is_number(duration) do
    segment = %Segment{
      text: String.trim(text),
      t0_ms: ms(offset_ms, start),
      t1_ms: ms(offset_ms, start + duration)
    }

    {:live, live_kind(final?, event["speech_final"]), segment}
  end

  defp live_event(_event, _offset_ms, payload), do: {:error, {:malformed, preview(payload)}}

  defp live_kind(false, _speech_final), do: :guess
  defp live_kind(true, true), do: :settle
  defp live_kind(true, _speech_final), do: :lock

  defp decode_event(%{"type" => "transcript.created"}, _offset_ms, _payload), do: :ready

  defp decode_event(%{"type" => "transcript.done"}, _offset_ms, _payload), do: :done

  defp decode_event(%{"type" => "error", "message" => message}, _offset_ms, _payload)
       when is_binary(message) do
    {:error, {:vendor, message}}
  end

  defp decode_event(
         %{
           "type" => "transcript.partial",
           "is_final" => true,
           "text" => text,
           "start" => start,
           "duration" => duration
         } = event,
         offset_ms,
         payload
       )
       when is_binary(text) and is_number(start) and is_number(duration) do
    partial_segment(event, text, start, duration, offset_ms, payload)
  end

  defp decode_event(%{"type" => "transcript.partial", "is_final" => false}, _offset_ms, _payload),
    do: :ignore

  defp decode_event(%{"type" => "transcript.partial"}, _offset_ms, payload),
    do: {:error, {:malformed, preview(payload)}}

  defp decode_event(%{"type" => type}, _offset_ms, _payload) when is_binary(type), do: :ignore

  defp decode_event(_event, _offset_ms, payload), do: {:error, {:malformed, preview(payload)}}

  defp partial_segment(event, text, start, duration, offset_ms, _payload) do
    case String.trim(text) do
      "" ->
        :ignore

      trimmed ->
        {if(event["speech_final"] == true, do: :utterance, else: :segment),
         %Segment{
           text: trimmed,
           t0_ms: ms(offset_ms, start),
           t1_ms: ms(offset_ms, start + duration),
           final?: true,
           words: words(Map.get(event, "words"), offset_ms)
         }}
    end
  end

  # Word timings are auxiliary: a list we cannot map entry-for-entry yields
  # `nil` rather than failing a segment whose transcript is perfectly good.
  defp words(list, offset_ms) when is_list(list),
    do: list |> Enum.map(&word(&1, offset_ms)) |> validated_words()

  defp words(_other, _offset_ms), do: nil

  defp word(%{"text" => text, "start" => start, "end" => stop}, offset_ms)
       when is_binary(text) and is_number(start) and is_number(stop) do
    %{text: text, t0_ms: ms(offset_ms, start), t1_ms: ms(offset_ms, stop)}
  end

  defp word(_other, _offset_ms), do: nil

  defp validated_words([]), do: nil

  defp validated_words(mapped) do
    case Enum.any?(mapped, &is_nil/1) do
      true -> nil
      false -> mapped
    end
  end

  defp ms(offset_ms, seconds), do: offset_ms + round(seconds * 1000)

  defp preview(payload), do: binary_part(payload, 0, min(byte_size(payload), 120))

  @impl true
  def init({consumer, api_key, opts}) do
    socket_mod = Keyword.get(opts, :socket_mod, WsSocket)
    live? = Keyword.get(opts, :live?, false)
    if live?, do: Process.flag(:sensitive, true)

    case socket_mod.start(url: url(live?), headers: headers(api_key), parent: self()) do
      {:ok, socket} -> {:ok, initial_state(consumer, api_key, opts, socket_mod, socket)}
      {:error, reason} -> {:stop, {:ws_start_failed, reason}}
    end
  end

  @impl true
  def handle_cast({:push_pcm, pcm}, %{live: nil} = state), do: {:noreply, push(state, pcm)}

  def handle_cast({:push_pcm, pcm}, state) do
    send(state.consumer, {:transcript_audio_taken, self(), byte_size(pcm)})
    whole(push(state, pcm))
  end

  def handle_cast(:finish, state), do: finish(state)

  @impl true
  def handle_call(:stop, _from, state) do
    terminal(state, {:error, :aborted})
    {:stop, :normal, :ok, state}
  end

  @impl true
  def handle_info({:transcription_ws, socket, {:frame, {:text, payload}}}, %{socket: socket} = s),
    do: text_frame(s, payload)

  def handle_info(
        {:transcription_ws, socket, {:frame, {:binary, _payload}}},
        %{socket: socket} = s
      ),
      do: malformed(s, "unexpected binary frame")

  def handle_info({:transcription_ws, socket, {:sent, bytes}}, %{socket: socket} = state),
    do: {:noreply, acked(state, bytes)}

  def handle_info({:transcription_ws, socket, {:disconnect, status}}, %{socket: socket} = state),
    do: disconnected(state, status)

  # No consumer send (it is the process that just died) — but the terminal
  # span still goes out: a consumer crash is the one terminal where only the
  # trace can say what the stream cost and why it ended.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{consumer_ref: ref} = state) do
    terminal(state, {:error, :consumer_down})
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{socket_ref: ref} = state),
    do: disconnected(state, {:down, reason})

  def handle_info(:reconnect, state), do: connect(state)

  def handle_info(:drain_timeout, state) do
    {:error, reason} =
      Timeouts.expired(:transcription_ws_close_drain, Timeouts.transcription_ws_close_drain(), %{
        session_id: Keyword.get(state.opts, :session_id)
      })

    fail(state, reason)
  end

  def handle_info(:send_stall, state), do: {:noreply, abort_stalled_socket(state)}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    close_socket(state)
    :ok
  end

  # A live stream's crash report shows nothing that was said.
  @impl true
  def format_status(%{state: %{live: nil}} = status), do: status
  def format_status(status), do: Support.private_status(status)

  defp initial_state(consumer, api_key, opts, socket_mod, socket) do
    %{
      consumer: consumer,
      consumer_ref: Process.monitor(consumer),
      socket: socket,
      socket_ref: Process.monitor(socket),
      socket_mod: socket_mod,
      api_key: api_key,
      opts: opts,
      ready?: false,
      sent_samples: 0,
      offset_ms: 0,
      outbox: Outbox.new(),
      reconnects: 0,
      malformed: 0,
      phase: :streaming,
      started_at_ms: System.monotonic_time(:millisecond),
      segments: 0,
      # The pieces sent whose utterance has not come whole yet: where each
      # starts and ends, and how many words it has.
      pieces: [],
      preview: "",
      live: if(Keyword.get(opts, :live?, false), do: %LiveTail{}),
      drain_timer: nil,
      stall_timer: nil
    }
  end

  defp push(state, pcm) do
    sendable? = sendable?(state)

    case Outbox.push(state.outbox, pcm, sendable?) do
      {:cast, pcm, outbox} -> deliver(%{state | outbox: outbox}, pcm)
      {:held, outbox} -> stall_watch(%{state | outbox: outbox}, sendable?)
      {:dropped, outbox} -> stall_watch(drop(state, outbox, sendable?), sendable?)
    end
  end

  # A live stream that dropped audio would be missing words nobody was told of.
  defp whole(%{outbox: %Outbox{dropped_bytes: 0}} = state), do: {:noreply, state}
  defp whole(state), do: fail(state, {:audio_backlog, Outbox.buffer_max_bytes()})

  # Audio waits for `transcript.created` (and for a reconnect to complete): the
  # server documents itself as not ready before it, so sending early loses it.
  defp sendable?(%{ready?: ready?}), do: ready?

  defp deliver(state, pcm) do
    :ok = state.socket_mod.send_binary(state.socket, pcm)
    %{state | sent_samples: state.sent_samples + div(byte_size(pcm), 2)}
  end

  defp drop(state, outbox, sendable?) do
    log_first_drop(state.outbox.dropped_bytes, sendable?)
    %{state | outbox: outbox}
  end

  # One line per stream — the drop repeats many times a second — and the two
  # causes read differently, because a full buffer after the server said it was
  # ready sends the operator to a stalled uplink, not to a slow handshake.
  defp log_first_drop(0, true) do
    Logger.error(
      "xai stream buffer full while the socket is not draining: dropping audio " <>
        "(cap #{Outbox.buffer_max_bytes()} bytes)"
    )
  end

  defp log_first_drop(0, false) do
    Logger.error(
      "xai stream buffer full before the connection was ready: dropping audio " <>
        "(cap #{Outbox.buffer_max_bytes()} bytes)"
    )
  end

  defp log_first_drop(_dropped_bytes, _sendable?), do: :ok

  defp flush_buffer(state) do
    case Outbox.flush(state.outbox) do
      {:empty, _outbox} -> state
      {:flush, pcm, outbox} -> deliver(%{state | outbox: outbox}, pcm)
    end
  end

  defp acked(state, bytes) do
    case Outbox.acked(state.outbox, bytes) do
      {:ok, outbox} -> %{state | outbox: outbox}
      {:flush, pcm, outbox} -> released(%{state | outbox: outbox}, pcm)
    end
  end

  # The held audio goes, and after it the end of it when that was waiting.
  defp released(state, pcm),
    do: state |> cancel_stall_timer() |> deliver(pcm) |> send_done_if_draining()

  # One deadline per contiguous stall: armed when a live socket first makes the
  # session hold audio, cancelled by the ack that reopens the window.
  defp stall_watch(state, false), do: state

  defp stall_watch(%{stall_timer: nil} = state, true) do
    stall_timer =
      Process.send_after(self(), :send_stall, Timeouts.transcription_ws_send_stall())

    %{state | stall_timer: stall_timer}
  end

  defp stall_watch(state, true), do: state

  defp cancel_stall_timer(%{stall_timer: nil} = state), do: state

  defp cancel_stall_timer(state) do
    Process.cancel_timer(state.stall_timer)
    # A deadline that fired while this ack was in flight has its message in the
    # mailbox already; drop it, or a window that just reopened would be aborted
    # by a stall that is over.
    receive do
      :send_stall -> :ok
    after
      0 -> :ok
    end

    %{state | stall_timer: nil}
  end

  # The socket has not acknowledged a frame for a whole deadline, so it is stuck
  # inside a blocking send. `close/1` is a cast and would queue behind the very
  # audio that is stuck; a kill is the only thing that lands. The session
  # monitors the socket, so the `:DOWN` runs the ordinary disconnect path —
  # bounded reconnect while streaming, `drain_interrupted` while draining.
  defp abort_stalled_socket(%{socket: socket} = state) when is_pid(socket) do
    {:error, _reason} =
      Timeouts.expired(:transcription_ws_send_stall, Timeouts.transcription_ws_send_stall(), %{
        session_id: Keyword.get(state.opts, :session_id)
      })

    Process.exit(socket, :kill)
    # The window stays closed until that `:DOWN`: audio already queued behind
    # the kill has to be held for the reconnect, not cast at a pid that is gone.
    %{state | stall_timer: nil}
  end

  defp finish(%{phase: :draining} = state), do: {:noreply, state}

  defp finish(state) do
    drain_timer =
      Process.send_after(self(), :drain_timeout, Timeouts.transcription_ws_close_drain())

    {:noreply, send_done(%{state | phase: :draining, drain_timer: drain_timer})}
  end

  # `audio.done` is the end of the audio, so it waits for readiness and for all
  # that is still held: xAI drops what comes after it. The ack that lets the
  # held audio go sends it (`acked/2`), and the drain deadline bounds the wait.
  defp send_done(%{ready?: true, outbox: %Outbox{buffer_bytes: 0}} = state) do
    :ok = state.socket_mod.send_text(state.socket, done_frame())
    state
  end

  defp send_done(state), do: state

  defp text_frame(state, payload) do
    case decode(state, payload) do
      {:segment, segment} -> {:noreply, piece(state, segment)}
      {:utterance, segment} -> {:noreply, utterance(state, segment)}
      {:live, kind, segment} -> {:noreply, emit_live(state, kind, segment)}
      :ready -> {:noreply, ready(state)}
      :done -> done(state)
      :ignore -> {:noreply, state}
      {:error, {:vendor, message}} -> fail(state, {:protocol_error, message})
      {:error, {:malformed, detail}} -> malformed(state, detail)
    end
  end

  defp decode(%{live: nil} = state, payload), do: decode_frame(payload, state.offset_ms)
  defp decode(state, payload), do: decode_live_frame(payload, state.offset_ms)

  defp ready(state) do
    %{state | ready?: true}
    |> flush_buffer()
    |> send_done_if_draining()
  end

  defp send_done_if_draining(%{phase: :draining} = state), do: send_done(state)
  defp send_done_if_draining(state), do: state

  # The end of the audio, if xAI was told of it with all of it behind. Else it
  # ended the stream for a reason of its own.
  defp done(%{phase: :streaming} = state), do: fail(state, {:vendor_error, "transcript.done"})

  defp done(state) do
    if state.ready? and not Outbox.unsent?(state.outbox),
      do: closed(state),
      else: fail(state, {:drain_interrupted, :transcript_done})
  end

  defp piece(state, segment) do
    piece = {segment.t0_ms, segment.t1_ms, LiveTail.word_count(segment.text)}
    emit(%{state | pieces: [piece | state.pieces]}, segment)
  end

  # Its pieces are the ones that start within it. Those after it are the next
  # one's, and those before it get no repeat any more.
  defp utterance(state, whole) do
    {later, past} = Enum.split_with(state.pieces, fn {t0_ms, _, _} -> t0_ms >= whole.t1_ms end)
    own = Enum.filter(past, fn {t0_ms, _, _} -> t0_ms >= whole.t0_ms end)
    beyond(%{state | pieces: later}, whole, own)
  end

  defp beyond(state, whole, []), do: emit(state, whole)

  defp beyond(state, whole, own) do
    said = own |> Enum.map(fn {_, _, words} -> words end) |> Enum.sum()

    case LiveTail.beyond(whole.text, said) do
      "" ->
        state

      rest ->
        t0_ms = own |> Enum.map(fn {_, t1_ms, _} -> t1_ms end) |> Enum.max() |> min(whole.t1_ms)
        emit(state, %{whole | text: rest, t0_ms: t0_ms, words: nil})
    end
  end

  defp emit(state, %Segment{} = segment) do
    send(state.consumer, {:transcript_segment, self(), segment})

    %{
      state
      | segments: state.segments + 1,
        preview: extend_preview(state.preview, segment.text)
    }
  end

  defp emit_live(state, kind, %Segment{} = segment) do
    {segment, live} = LiveTail.put(state.live, kind, segment)
    sent(%{state | live: live}, segment)
  end

  defp sent(state, :none), do: state

  defp sent(state, segment) do
    send(state.consumer, {:transcript_segment, self(), segment})
    %{state | segments: state.segments + 1}
  end

  defp malformed(%{live: %LiveTail{}} = state, _detail), do: count_malformed(state, "withheld")
  defp malformed(state, detail), do: count_malformed(state, detail)

  defp count_malformed(state, detail) do
    Logger.warning("xai stream frame undecodable: #{detail}")
    state = %{state | malformed: state.malformed + 1}

    case state.malformed > @max_malformed_frames do
      true -> fail(state, {:protocol_error, detail})
      false -> {:noreply, state}
    end
  end

  # A clean close with audio that has not left heard none of that.
  defp disconnected(%{phase: :draining} = state, status) do
    case drain_close?(status) and not Outbox.unsent?(state.outbox) do
      true -> closed(state)
      false -> fail(state, {:drain_interrupted, status})
    end
  end

  defp disconnected(%{reconnects: reconnects} = state, status)
       when reconnects >= @max_reconnects do
    fail(state, {:reconnect_exhausted, status})
  end

  defp disconnected(state, _status) do
    Process.demonitor(state.socket_ref, [:flush])
    Process.send_after(self(), :reconnect, @reconnect_delay_ms)
    state = cancel_stall_timer(state)

    {:noreply,
     %{
       state
       | socket: nil,
         socket_ref: nil,
         ready?: false,
         live: state.live && %LiveTail{},
         pieces: [],
         outbox: Outbox.disconnected(state.outbox),
         reconnects: state.reconnects + 1,
         offset_ms: state.offset_ms + samples_to_ms(state.sent_samples),
         sent_samples: 0
     }}
  end

  # xAI's own close after `audio.done` arrives as a remote-normal status:
  # WebSockex spells a code-less close frame `{:remote, :normal}` and a close
  # carrying 1000 — the RFC form of normal closure — `{:remote, 1000, payload}`
  # (`:closed` is the same close reported without a reason). Anything else — a
  # socket crash routed here as `{:down, reason}`, a transport error, a status
  # this codec has never seen — cut the drain before `transcript.done`, so it
  # fails loudly instead of passing for a finished stream.
  defp drain_close?(%{reason: {:remote, :normal}}), do: true
  defp drain_close?(%{reason: {:remote, 1000, _payload}}), do: true
  defp drain_close?(:closed), do: true
  defp drain_close?({:down, :normal}), do: true
  defp drain_close?(_status), do: false

  defp connect(state) do
    opened =
      state.socket_mod.start(
        url: url(state.live != nil),
        headers: headers(state.api_key),
        parent: self()
      )

    case opened do
      {:ok, socket} ->
        {:noreply, %{state | socket: socket, socket_ref: Process.monitor(socket)}}

      {:error, reason} ->
        fail(state, {:ws_start_failed, reason})
    end
  end

  defp closed(state) do
    send(
      state.consumer,
      {:transcript_stream_closed, self(), %{segments: state.segments, dropped: 0}}
    )

    terminal(state, {:ok, state.preview})
    {:stop, :normal, state}
  end

  defp fail(state, reason) do
    send(state.consumer, {:transcript_stream_error, self(), reason})
    terminal(state, {:error, reason})
    {:stop, :normal, state}
  end

  defp terminal(state, result) do
    duration_ms = System.monotonic_time(:millisecond) - state.started_at_ms
    Support.emit_stream_call(@provider, XAI.telemetry_model(), state.opts, result, duration_ms)
    log_dropped_bytes(state)
    close_socket(state)
  end

  defp log_dropped_bytes(%{outbox: %Outbox{dropped_bytes: 0}}), do: :ok

  defp log_dropped_bytes(state),
    do: Logger.error("xai stream dropped #{state.outbox.dropped_bytes} bytes of audio")

  defp close_socket(%{socket: nil}), do: :ok
  defp close_socket(state), do: state.socket_mod.close(state.socket)

  defp samples_to_ms(samples), do: div(samples * 1000, @sample_rate)

  defp extend_preview(preview, text) do
    case String.length(preview) >= @stream_preview_chars do
      true -> preview
      false -> String.slice(join_preview(preview, text), 0, @stream_preview_chars)
    end
  end

  defp join_preview("", text), do: text
  defp join_preview(preview, text), do: preview <> " " <> text
end
