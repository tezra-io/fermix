defmodule FermixCore.Transcription.OpenAILive do
  @moduledoc """
  A live OpenAI transcription session: s16le/16 kHz/mono PCM in over one
  WebSocket, words out as they are spoken, per the live half of the
  `FermixCore.Transcription.StreamSession` contract.

  Wire shape taken from OpenAI's realtime transcription guide
  (https://developers.openai.com/api/docs/guides/realtime-transcription,
  retrieved 2026-12-24): the connection names its intent and no model, the
  first frame is a `session.update` that selects `gpt-live-transcribe`, 24 kHz
  PCM and no turn detection (the model supports none), and audio follows in
  `input_audio_buffer.append` frames. Words come back while the audio still
  does, as `delta` events to append; `input_audio_buffer.commit` ends the turn
  and is answered by `completed`, whose transcript replaces them.

  One session is one turn: it commits once, on `finish/1`, after the last of
  the audio is on its way, and ends on that turn's `completed`. Less than the
  100 ms OpenAI takes in a commit is nothing said, and the session closes
  without one.

  There is no reconnect. The words so far live in the turn, so a second
  connection would start another one without them; a cut connection ends the
  stream, and the consumer keeps what it was sent. Audio goes through
  `FermixCore.Transcription.Outbox`, so an uplink that stops draining is
  bounded: a full window nothing leaves ends the stream, and so does a full
  buffer. `FermixCore.Transcription.Deadlines` says when nothing has moved for
  too long, there and after the finish.

  Opened with `wait?: true` it waits for `begin/1`
  (`FermixCore.Transcription.StreamSession`, under a stream that waits): the
  connection is made and told what it is for, and nothing else is sent on it but
  a ping every 15 seconds. OpenAI ends a session after an hour whatever it did.

  This is someone's own speech on its way to a message box: neither it nor
  what OpenAI said is in a log line, a trace or a crash report. OpenAI's code
  for an error is not its words, and goes with the reason.
  """

  use GenServer

  require Logger

  alias FermixCore.Timeouts
  alias FermixCore.Transcription.Deadlines
  alias FermixCore.Transcription.Outbox
  alias FermixCore.Transcription.Segment
  alias FermixCore.Transcription.Support
  alias FermixCore.Transcription.Upsample
  alias FermixCore.Transcription.WsSocket

  @provider :openai
  @model "gpt-live-transcribe"
  # How long OpenAI listens on before it writes a word. It gives no figures.
  # Measured on 2026-12-24 over 134 words: "low" wrote them some 0.2 s sooner
  # than with nothing sent and got as many right. "minimal" was 0.5 s sooner and
  # misheard the first words when there was noise around them.
  @delay "low"
  @rate 24_000
  # 100 ms of 24 kHz audio, the least OpenAI accepts in one commit.
  @min_commit_bytes 4_800
  @max_malformed_frames 5
  # How often a session that waits asks for a sign of life, and how long it gives
  # OpenAI to send one.
  @ping_ms 15_000
  @pong_ms 5_000
  @transcription "conversation.item.input_audio_transcription."
  # OpenAI's codes for what only the owner of the account can put right
  # (https://developers.openai.com/api/docs/guides/error-codes). A balance or a
  # limit used up may come with the type they share, `insufficient_quota`.
  @account_errors %{
    "invalid_api_key" => :refused,
    "insufficient_quota" => :no_credit,
    "credit_balance_exhausted" => :no_credit,
    "organization_spend_limit_exceeded" => :no_credit,
    "project_spend_limit_exceeded" => :no_credit,
    "api_key_spend_limit_exceeded" => :no_credit,
    "organization_usage_limit_exceeded" => :no_credit,
    "model_not_found" => :no_access
  }
  # OpenAI's error codes and types are fixed identifiers.
  @identifier ~r/\A[a-z0-9_.]{1,64}\z/

  @doc """
  Starts a live session and returns its pid, connected and ready to accept
  audio. `base_url` is the REST base the key belongs to. Unlinked: the session
  is consumer-owned.
  """
  @spec open(pid(), String.t(), String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def open(consumer, base_url, api_key, opts)
      when is_pid(consumer) and is_binary(base_url) and is_binary(api_key) and is_list(opts) do
    GenServer.start(__MODULE__, {consumer, base_url, api_key, opts})
  end

  @doc "The realtime address beside a REST base: the same host, over a WebSocket."
  @spec url(String.t()) :: String.t()
  def url(base_url) when is_binary(base_url) do
    socket_base = base_url |> String.trim_trailing("/") |> String.replace_prefix("http", "ws")
    socket_base <> "/realtime?intent=transcription"
  end

  @doc "The upgrade headers: OpenAI's API key as a bearer token."
  @spec headers(String.t()) :: [{String.t(), String.t()}]
  def headers(api_key) when is_binary(api_key), do: [{"Authorization", "Bearer #{api_key}"}]

  @doc "The first frame: a transcription session on the live model, with turns ended here."
  @spec session_frame() :: String.t()
  def session_frame do
    Jason.encode!(%{
      type: "session.update",
      session: %{
        type: "transcription",
        audio: %{
          input: %{
            format: %{type: "audio/pcm", rate: @rate},
            transcription: %{model: @model, delay: @delay},
            turn_detection: nil
          }
        }
      }
    })
  end

  @doc "The frame that carries a stretch of 24 kHz audio."
  @spec audio_frame(binary()) :: String.t()
  def audio_frame(audio) when is_binary(audio),
    do: Jason.encode!(%{type: "input_audio_buffer.append", audio: Base.encode64(audio)})

  @doc "The frame that ends the turn."
  @spec commit_frame() :: String.t()
  def commit_frame, do: ~s({"type":"input_audio_buffer.commit"})

  @doc """
  What one text frame says. An error is OpenAI's code for it and never its
  words; a frame that cannot be read says only that.
  """
  @spec decode_frame(binary()) ::
          {:delta, String.t()}
          | {:completed, String.t()}
          | :ignore
          | {:error, {atom(), String.t()}}
          | :malformed
  def decode_frame(payload) when is_binary(payload) do
    case Jason.decode(payload) do
      {:ok, %{"type" => type} = event} when is_binary(type) -> decode_event(type, event)
      _unreadable -> :malformed
    end
  end

  defp decode_event(@transcription <> "delta", %{"delta" => delta}) when is_binary(delta),
    do: {:delta, delta}

  defp decode_event(@transcription <> "completed", %{"transcript" => transcript})
       when is_binary(transcript),
       do: {:completed, transcript}

  defp decode_event(@transcription <> "failed", event), do: {:error, vendor_error(event)}
  defp decode_event(@transcription <> _known, _event), do: :malformed
  defp decode_event("error", event), do: {:error, vendor_error(event)}
  defp decode_event(_type, _event), do: :ignore

  # The kind by the code, or else by the type, which is the broader of the two,
  # and the first of them that is there.
  defp vendor_error(event) do
    error = if is_map(event["error"]), do: event["error"], else: %{}
    codes = for key <- ["code", "type"], is_binary(error[key]), do: identifier(error[key])
    {Enum.find_value(codes, :vendor_error, &@account_errors[&1]), List.first(codes) || "error"}
  end

  # A code goes into a log line, so what is not one does not pass for it.
  defp identifier(code), do: if(code =~ @identifier, do: code, else: "error")

  @impl true
  def init({consumer, base_url, api_key, opts}) do
    Process.flag(:sensitive, true)
    socket_mod = Keyword.get(opts, :socket_mod, WsSocket)

    case socket_mod.start(url: url(base_url), headers: headers(api_key), parent: self()) do
      {:ok, socket} ->
        :ok = socket_mod.send_text(socket, session_frame())
        {:ok, consumer |> initial_state(opts, socket_mod, socket) |> opened(opts)}

      {:error, reason} ->
        {:stop, {:ws_start_failed, reason}}
    end
  end

  @impl true
  def handle_cast({:push_pcm, _late}, %{phase: phase} = state) when phase != :streaming,
    do: {:noreply, state}

  def handle_cast({:push_pcm, pcm}, state) do
    send(state.consumer, {:transcript_audio_taken, self(), byte_size(pcm)})
    {audio, waiting} = Upsample.push(state.waiting, pcm)
    whole(push(%{state | waiting: waiting}, audio))
  end

  def handle_cast(:finish, %{phase: :streaming} = state) do
    %{state | phase: :finishing, deadlines: Deadlines.finishing(state.deadlines), waiting: ""}
    |> push(Upsample.flush(state.waiting))
    |> end_turn()
  end

  def handle_cast(:finish, state), do: {:noreply, state}

  def handle_cast(:begin, %{phase: :waiting} = state),
    do: {:noreply, %{calm(state) | phase: :streaming, started_at_ms: now()}}

  def handle_cast(:release, %{phase: :waiting} = state), do: {:stop, :normal, state}

  @impl true
  def handle_call(:stop, _from, state) do
    terminal(state, {:error, :aborted})
    {:stop, :normal, :ok, state}
  end

  @impl true
  def handle_info({:transcription_ws, socket, {:frame, {:text, payload}}}, %{socket: socket} = s),
    do: event(s, decode_frame(payload))

  def handle_info({:transcription_ws, socket, {:frame, _binary}}, %{socket: socket} = state),
    do: event(state, :malformed)

  def handle_info({:transcription_ws, socket, {:sent, bytes}}, %{socket: socket} = state),
    do: state |> moved() |> acked(bytes) |> end_turn()

  def handle_info({:transcription_ws, socket, {:disconnect, status}}, %{socket: socket} = state),
    do: disconnected(state, status)

  def handle_info({:transcription_ws, socket, :pong}, %{socket: socket, phase: :waiting} = s) do
    send(s.consumer, {:transcript_stream_alive, self()})
    {:noreply, expect(s, :ping, @ping_ms)}
  end

  def handle_info({:ping, token}, %{beat: {token, _timer}} = state) do
    :ok = state.socket_mod.ping(state.socket)
    {:noreply, expect(state, :unanswered, @pong_ms)}
  end

  def handle_info({:unanswered, token}, %{beat: {token, _timer}} = state),
    do: fail(state, :unanswered)

  # No consumer send (it is the process that just died), and the terminal span
  # still goes out: only the trace can say what the stream cost.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{consumer_ref: ref} = state) do
    terminal(state, {:error, :consumer_down})
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{socket_ref: ref} = state),
    do: disconnected(state, {:down, reason})

  def handle_info(over, state) when over in [:drain_timeout, :drain_total, :send_stall],
    do: fail(state, expired(state, Deadlines.limit(over)))

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    close_socket(state)
    :ok
  end

  # A crash report shows nothing that was said.
  @impl true
  def format_status(status), do: Support.private_status(status)

  defp initial_state(consumer, opts, socket_mod, socket) do
    %{
      consumer: consumer,
      consumer_ref: Process.monitor(consumer),
      socket: socket,
      socket_ref: Process.monitor(socket),
      socket_mod: socket_mod,
      opts: opts,
      waiting: "",
      outbox: Outbox.new(),
      audio_bytes: 0,
      words: "",
      phase: :streaming,
      malformed: 0,
      segments: 0,
      started_at_ms: now(),
      deadlines: %Deadlines{},
      # While it waits: the next ping, or the end of the wait for its answer.
      beat: nil
    }
  end

  defp opened(state, opts) do
    if Keyword.get(opts, :wait?, false),
      do: expect(%{state | phase: :waiting}, :ping, @ping_ms),
      else: state
  end

  # One timer, and only the last one armed counts: each has a token of its own.
  defp expect(state, what, ms) do
    token = make_ref()
    %{calm(state) | beat: {token, Process.send_after(self(), {what, token}, ms)}}
  end

  defp calm(%{beat: nil} = state), do: state

  defp calm(%{beat: {_token, timer}} = state) do
    Process.cancel_timer(timer)
    %{state | beat: nil}
  end

  # Audio dropped here would be words nobody was told are missing.
  defp whole(%{outbox: %Outbox{dropped_bytes: 0}} = state), do: {:noreply, state}
  defp whole(state), do: fail(state, {:audio_backlog, Outbox.buffer_max_bytes()})

  defp push(state, ""), do: state

  defp push(state, audio) do
    state = %{state | audio_bytes: state.audio_bytes + byte_size(audio)}

    case Outbox.push(state.outbox, audio, true) do
      {:cast, audio, outbox} -> deliver(%{state | outbox: outbox}, audio)
      {_held_or_dropped, outbox} -> stalled(%{state | outbox: outbox})
    end
  end

  defp deliver(state, audio) do
    :ok = state.socket_mod.send_audio_text(state.socket, audio_frame(audio), byte_size(audio))
    state
  end

  defp acked(state, bytes) do
    case Outbox.acked(state.outbox, bytes) do
      {:ok, outbox} -> %{state | outbox: outbox}
      {:flush, audio, outbox} -> released(%{state | outbox: outbox}, audio)
    end
  end

  defp released(state, audio) do
    state = %{state | deadlines: Deadlines.flowing(state.deadlines)}
    Enum.reduce(Outbox.pieces(audio), state, &deliver(&2, &1))
  end

  defp stalled(state), do: %{state | deadlines: Deadlines.stalled(state.deadlines)}
  defp moved(state), do: %{state | deadlines: Deadlines.moved(state.deadlines)}

  # The commit goes after the last of the audio, never past audio still held.
  defp end_turn(%{phase: :finishing, outbox: %Outbox{buffer_bytes: 0}} = state) do
    if state.audio_bytes < @min_commit_bytes, do: closed(state), else: commit(state)
  end

  defp end_turn(state), do: {:noreply, state}

  defp commit(state) do
    :ok = state.socket_mod.send_text(state.socket, commit_frame())
    {:noreply, %{state | phase: :committed}}
  end

  defp event(state, {:delta, delta}) do
    state = moved(%{state | words: state.words <> delta})
    {:noreply, emit(state, state.words, false)}
  end

  defp event(state, {:completed, transcript}),
    do: turn_over(%{emit(state, transcript, true) | words: ""})

  defp event(state, {:error, reason}), do: fail(state, reason)

  defp event(state, :ignore), do: {:noreply, state}

  defp event(%{malformed: count} = state, :malformed) when count >= @max_malformed_frames,
    do: fail(state, {:protocol_error, "undecodable frames"})

  defp event(state, :malformed) do
    Logger.warning("openai live transcription frame undecodable")
    {:noreply, %{state | malformed: state.malformed + 1}}
  end

  defp turn_over(%{phase: :committed} = state), do: closed(state)
  defp turn_over(state), do: {:noreply, state}

  # Every guess and the final words are the whole turn, so they start where it
  # did and each replaces the one before.
  defp emit(state, words, final?) do
    segment = %Segment{
      text: String.trim(words),
      t0_ms: 0,
      t1_ms: div(state.audio_bytes * 1000, @rate * 2),
      final?: final?
    }

    send(state.consumer, {:transcript_segment, self(), segment})
    %{state | segments: state.segments + 1}
  end

  # OpenAI accepts the connection before it has looked at the key, and a close
  # that names what it refused is all that is sure to arrive.
  defp disconnected(state, %{reason: {:remote, _code, message}} = status)
       when is_binary(message) do
    case Enum.find(@account_errors, fn {code, _kind} -> String.contains?(message, code) end) do
      {code, kind} -> fail(state, {kind, code})
      nil -> cut(state, status)
    end
  end

  defp disconnected(state, status), do: cut(state, status)

  defp cut(%{phase: phase} = state, status) when phase in [:waiting, :streaming],
    do: fail(state, {:reconnect_exhausted, status})

  defp cut(state, status), do: fail(state, {:drain_interrupted, status})

  defp closed(state) do
    send(
      state.consumer,
      {:transcript_stream_closed, self(), %{segments: state.segments, dropped: 0}}
    )

    terminal(state, {:ok, ""})
    {:stop, :normal, state}
  end

  defp fail(state, reason) do
    send(state.consumer, {:transcript_stream_error, self(), reason})
    terminal(state, {:error, reason})
    {:stop, :normal, state}
  end

  defp expired(state, {name, ms}) do
    {:error, reason} =
      Timeouts.expired(name, ms, %{session_id: Keyword.get(state.opts, :session_id)})

    reason
  end

  # Nobody has dictated anything on one that waits.
  defp terminal(%{phase: :waiting} = state, _result), do: close_socket(state)

  defp terminal(state, result) do
    duration_ms = now() - state.started_at_ms
    Support.emit_stream_call(@provider, @model, state.opts, result, duration_ms)
    close_socket(state)
  end

  defp close_socket(state), do: state.socket_mod.close(state.socket)

  defp now, do: System.monotonic_time(:millisecond)
end
