defmodule FermixCore.Transcription.Local.StreamSession do
  @moduledoc """
  On-device streaming session: s16le/16 kHz/mono PCM in over a `fermix-stt`
  sidecar, segments out, per the `FermixCore.Transcription.StreamSession`
  contract.

  One sidecar is spawned per session with one language pack, so the pack is
  loaded once and the stream opened before the first audio: the sidecar's time
  starts at that audio. Audio rides base64 inside `audio` frames capped at
  `Sidecar.audio_chunk_bytes/0`, whole samples only; a partial sample waits for
  the next push.

  Opened with `live?: true` (`open_live/2`), it is a live stream: the sidecar
  sends each stretch of speech as guesses (`final?: false`) and then settles it,
  every segment of a stretch at the stretch's start, and they pass to the
  consumer as they are, a guess with no words included, since it takes the
  stretch's words back. A stretch settled with no words takes its guesses back
  the same way. Each push is answered with `{:transcript_audio_taken, ...}`.
  Otherwise (`open_stream/2`, meetings) the sidecar sends settled stretches
  only, and one with no words is left out.

  Opened with `wait?: true` as well, it waits for `begin/1`: the sidecar is up,
  its pack loaded and its stream open, and nothing else happens but a `ping`
  every 15 seconds, whose `pong` the consumer hears as
  `{:transcript_stream_alive, ...}`. With none within 5 seconds it fails as
  `:unanswered`. How long one may wait is the consumer's to say.

  There is deliberately **no respawn**: the pipe is local, so a sidecar that
  dies is a bug to surface (`{:sidecar_exit, status}`), not a condition to retry
  around. One that closes its input without exiting is the same failure, with
  the port's reason (`:epipe`), and its group is killed. The bounded things here
  are the two deadlines — the pack load at start and the flush after
  `stream_end` — both named in `FermixCore.Timeouts`, and the wait for a `pong`.

  No write waits on the sidecar. What its full input cannot take yet is held, in
  order, and offered again every 20 ms; past `Outbox.buffer_max_bytes/0` of
  held audio, the hosted sessions' bound, the stream ends with
  `{:audio_backlog, bytes}`. A sidecar that stops reading therefore never holds
  the session: `stop/1`, its consumer's death and the flush deadline still end
  it.

  What is said is somebody's own speech: it is in no log line and no crash
  report, and a live dictation's provider call carries none of it
  (`FermixCore.Transcription.Support`).
  """

  use GenServer

  alias FermixCore.Timeouts
  alias FermixCore.Transcription.Local.Sidecar
  alias FermixCore.Transcription.Outbox
  alias FermixCore.Transcription.Segment
  alias FermixCore.Transcription.Support

  @provider :local
  @stream_id "s1"
  @sample_rate 16_000
  @format "s16le"
  @channels 1
  @stream_preview_chars 500
  # How often a session that waits asks its sidecar for a sign of life, and how
  # long it gives it to answer.
  @ping_ms 15_000
  @pong_ms 5_000
  # How often what a full input could not take is offered to it again.
  @drain_ms 20

  @doc """
  Starts a session and returns its pid, with the sidecar spawned, handshaken,
  its pack loaded and its stream open. Unlinked — the session is
  consumer-owned.

  `opts` needs `pack:` (the pack's folder) and `language:`, and takes `live?:`,
  `wait?:`, `session_id:` and `agent:`, plus the `Sidecar.open/1` seams.
  """
  @spec open(pid(), keyword()) :: {:ok, pid()} | {:error, term()}
  def open(consumer, opts) when is_pid(consumer) and is_list(opts),
    do: GenServer.start(__MODULE__, {consumer, opts})

  @doc "The model a session's provider call names: the engine and the pack."
  @spec model(Path.t()) :: String.t()
  def model(pack) when is_binary(pack), do: "tinyasr/" <> Path.basename(pack)

  @impl true
  def init({consumer, opts}) do
    Process.flag(:sensitive, true)
    # For the port alone (the session is linked to nothing else): a write that
    # meets the sidecar's closed input ends the port with no exit status, and
    # that must end the stream with an error, not the session with nothing said.
    Process.flag(:trap_exit, true)

    with {:ok, sidecar} <- Sidecar.open(opts),
         {:ok, sidecar} <- start_stream(sidecar, opts) do
      {:ok, consumer |> initial_state(opts, sidecar) |> opened(opts)}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_cast({:push_pcm, _late}, %{phase: phase} = state) when phase != :streaming,
    do: {:noreply, state}

  def handle_cast({:push_pcm, pcm}, state) do
    if state.live?, do: send(state.consumer, {:transcript_audio_taken, self(), byte_size(pcm)})
    push(state, pcm)
  end

  def handle_cast(:finish, %{phase: :streaming} = state), do: finish(state)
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
  def handle_info({port, {:data, data}}, %{sidecar: %{port: port}} = state),
    do: port_data(state, data)

  def handle_info({port, {:exit_status, status}}, %{sidecar: %{port: port}} = state),
    do: fail(detached(state), {:sidecar_exit, status})

  def handle_info({:EXIT, port, reason}, %{sidecar: %{port: port}} = state),
    do: fail(detached(state), Sidecar.exited(state.sidecar, reason))

  def handle_info({:drain, token}, %{drain: token} = state),
    do: %{state | drain: nil} |> drain() |> sent()

  def handle_info({:ping, token}, %{beat: {token, _timer}} = state) do
    case transmit(state, %{"op" => "ping", "id" => @stream_id}, 0) do
      {:ok, state} -> {:noreply, expect(state, :unanswered, @pong_ms)}
      failed -> sent(failed)
    end
  end

  def handle_info({:unanswered, token}, %{beat: {token, _timer}} = state),
    do: fail(state, :unanswered)

  # No consumer send (it is the process that just died) — but the terminal
  # span still goes out: a consumer crash is the one terminal where only the
  # trace can say why the stream ended.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{consumer_ref: ref} = state) do
    terminal(state, {:error, :consumer_down})
    {:stop, :normal, state}
  end

  def handle_info(:flush_timeout, state) do
    {:error, reason} =
      Timeouts.expired(:stt_sidecar_flush, Sidecar.flush_timeout(state.opts), %{
        session_id: Keyword.get(state.opts, :session_id)
      })

    fail(state, reason)
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Sidecar.close(state.sidecar)
    :ok
  end

  # A crash report shows nothing that was said.
  @impl true
  def format_status(status), do: Support.private_status(status)

  # The stream-start wait covers the pack load, which is why it uses the hello
  # budget rather than a tighter one.
  defp start_stream(sidecar, opts) do
    op = %{
      "op" => "stream_start",
      "id" => @stream_id,
      "language" => Keyword.fetch!(opts, :language),
      "live" => Keyword.get(opts, :live?, false),
      "sample_rate" => @sample_rate,
      "format" => @format,
      "channels" => @channels
    }

    budget = Sidecar.hello_timeout(opts)

    case Sidecar.send_by(sidecar, op, System.monotonic_time(:millisecond) + budget) do
      :ok ->
        await_started(sidecar, opts)

      {:error, :closed} ->
        refuse_closed(sidecar)

      {:error, :busy} ->
        refuse(sidecar, hello_expired(budget, opts))
    end
  end

  defp hello_expired(budget, opts) do
    {:error, reason} =
      Timeouts.expired(:stt_sidecar_hello, budget, %{session_id: Keyword.get(opts, :session_id)})

    reason
  end

  defp await_started(sidecar, opts) do
    case Sidecar.await(sidecar, Sidecar.hello_timeout(opts), :stt_sidecar_hello) do
      {:ok, %{"event" => "stream_started"}, sidecar} ->
        {:ok, sidecar}

      {:ok, %{"event" => "error"} = frame, sidecar} ->
        refuse(sidecar, Sidecar.error_reason(frame))

      {:ok, frame, sidecar} ->
        refuse(sidecar, {:protocol_error, {:unexpected_event, Map.get(frame, "event")}})

      {:error, reason, sidecar} ->
        refuse(sidecar, reason)
    end
  end

  defp refuse(sidecar, reason) do
    Sidecar.close(sidecar)
    {:error, reason}
  end

  defp refuse_closed(sidecar) do
    {reason, gone} = Sidecar.closed(sidecar)
    refuse(gone, reason)
  end

  defp initial_state(consumer, opts, sidecar) do
    %{
      consumer: consumer,
      consumer_ref: Process.monitor(consumer),
      sidecar: sidecar,
      opts: opts,
      model: model(Keyword.fetch!(opts, :pack)),
      live?: Keyword.get(opts, :live?, false),
      phase: :streaming,
      # A partial sample from the last push.
      carry: "",
      segments: 0,
      preview: "",
      started_at_ms: now(),
      # While it waits: the next ping, or the end of the wait for its answer.
      beat: nil,
      # What the sidecar's full input has not taken yet, in order: each op with
      # the bytes of audio it carries, their sum, and the armed offer's token.
      backlog: :queue.new(),
      held_bytes: 0,
      drain: nil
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

  defp push(state, pcm) do
    audio = state.carry <> pcm
    whole = byte_size(audio) - rem(byte_size(audio), 2)
    <<samples::binary-size(whole), carry::binary>> = audio

    %{state | carry: carry} |> send_audio(samples) |> sent()
  end

  defp send_audio(state, ""), do: {:ok, state}

  defp send_audio(state, samples) do
    Enum.reduce_while(Sidecar.chunk_pcm(samples), {:ok, state}, fn chunk, {:ok, state} ->
      op = %{"op" => "audio", "id" => @stream_id, "pcm" => Base.encode64(chunk)}

      case transmit(state, op, byte_size(chunk)) do
        {:ok, state} -> {:cont, {:ok, state}}
        failed -> {:halt, failed}
      end
    end)
  end

  # A partial sample left at the end is half a sample of silence: dropped.
  defp finish(state) do
    _timer = Process.send_after(self(), :flush_timeout, Sidecar.flush_timeout(state.opts))
    state = %{state | phase: :finishing, carry: ""}

    state |> transmit(%{"op" => "stream_end", "id" => @stream_id}, 0) |> sent()
  end

  # Every op once the stream is open goes out here, behind anything held.
  defp transmit(state, op, bytes) do
    if :queue.is_empty(state.backlog), do: offer(state, op, bytes), else: hold(state, op, bytes)
  end

  defp offer(state, op, bytes) do
    case Sidecar.send_op(state.sidecar, op) do
      :ok -> {:ok, state}
      :busy -> hold(state, op, bytes)
      {:error, :closed} -> {:error, :closed, state}
    end
  end

  defp hold(state, op, bytes) do
    held = state.held_bytes + bytes
    state = %{state | backlog: :queue.in({op, bytes}, state.backlog), held_bytes: held}

    if held > Outbox.buffer_max_bytes(),
      do: {:error, :backlog, state},
      else: {:ok, drain_soon(state)}
  end

  defp drain_soon(%{drain: nil} = state) do
    token = make_ref()
    Process.send_after(self(), {:drain, token}, @drain_ms)
    %{state | drain: token}
  end

  defp drain_soon(state), do: state

  # Offers the held ops in order until the input is full again or none is left.
  defp drain(state) do
    case :queue.out(state.backlog) do
      {:empty, _none} -> {:ok, state}
      {{:value, {op, bytes}}, rest} -> drain_one(state, op, bytes, rest)
    end
  end

  defp drain_one(state, op, bytes, rest) do
    case Sidecar.send_op(state.sidecar, op) do
      :ok -> drain(%{state | backlog: rest, held_bytes: state.held_bytes - bytes})
      :busy -> {:ok, drain_soon(state)}
      {:error, :closed} -> {:error, :closed, state}
    end
  end

  defp sent({:ok, state}), do: {:noreply, state}

  defp sent({:error, :closed, state}) do
    {reason, sidecar} = Sidecar.closed(state.sidecar)
    fail(%{state | sidecar: sidecar}, reason)
  end

  defp sent({:error, :backlog, state}),
    do: fail(state, {:audio_backlog, Outbox.buffer_max_bytes()})

  defp port_data(state, data) do
    case Sidecar.handle_data(state.sidecar, data) do
      {:line, frame, sidecar} -> event(%{state | sidecar: sidecar}, frame)
      {:partial, sidecar} -> {:noreply, %{state | sidecar: sidecar}}
      {:error, reason, sidecar} -> fail(%{state | sidecar: sidecar}, reason)
    end
  end

  defp event(state, %{"event" => "segment"} = frame) do
    case segment(frame) do
      {:ok, segment} -> {:noreply, heard(state, segment)}
      :malformed -> fail(state, {:protocol_error, {:malformed_segment, Map.get(frame, "id")}})
    end
  end

  defp event(%{phase: :waiting} = state, %{"event" => "pong"}) do
    send(state.consumer, {:transcript_stream_alive, self()})
    {:noreply, expect(state, :ping, @ping_ms)}
  end

  # The answer to a ping sent just before `begin/1`: the stream needs none now.
  defp event(state, %{"event" => "pong"}), do: {:noreply, state}

  defp event(state, %{"event" => "stream_done"}), do: closed(state)

  defp event(state, %{"event" => "error"} = frame),
    do: fail(state, Sidecar.error_reason(frame))

  defp event(state, frame),
    do: fail(state, {:protocol_error, {:unexpected_event, Map.get(frame, "event")}})

  defp segment(%{
         "text" => text,
         "t0_ms" => t0,
         "t1_ms" => t1,
         "final" => final?,
         "join" => join?
       })
       when is_binary(text) and is_integer(t0) and is_integer(t1) and t0 >= 0 and t1 >= t0 and
              is_boolean(final?) and is_boolean(join?) do
    {:ok, %Segment{text: String.trim(text), t0_ms: t0, t1_ms: t1, final?: final?, join?: join?}}
  end

  defp segment(_frame), do: :malformed

  # No words settled nothing: a live stream takes the stretch's guesses back,
  # and any other had sent none, so it is told nothing.
  defp heard(%{live?: false} = state, %Segment{text: ""}), do: state

  defp heard(state, %Segment{text: ""} = segment),
    do: deliver(state, %{segment | final?: false})

  defp heard(state, %Segment{final?: true} = segment),
    do: %{deliver(state, segment) | preview: extend_preview(state.preview, segment.text)}

  defp heard(state, segment), do: deliver(state, segment)

  defp deliver(state, segment) do
    send(state.consumer, {:transcript_segment, self(), segment})
    %{state | segments: state.segments + 1}
  end

  # A local stream drops nothing: there is no network between the two processes,
  # so a lost segment would be a crash, which is reported as an error instead.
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

  # Nobody has dictated anything on one that waits.
  defp terminal(%{phase: :waiting} = state, _result), do: Sidecar.close(state.sidecar)

  defp terminal(state, result) do
    duration_ms = now() - state.started_at_ms
    Support.emit_stream_call(@provider, state.model, state.opts, result, duration_ms)
    Sidecar.close(state.sidecar)
  end

  defp detached(state), do: %{state | sidecar: %{state.sidecar | port: nil}}

  defp extend_preview(preview, text) do
    case String.length(preview) >= @stream_preview_chars do
      true -> preview
      false -> String.slice(join_preview(preview, text), 0, @stream_preview_chars)
    end
  end

  defp join_preview("", text), do: text
  defp join_preview(preview, text), do: preview <> " " <> text

  defp now, do: System.monotonic_time(:millisecond)
end
