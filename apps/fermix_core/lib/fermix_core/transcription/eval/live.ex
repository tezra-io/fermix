defmodule FermixCore.Transcription.Eval.Live do
  @moduledoc """
  The live tier of the transcription eval (M129 Stage 2): each fixture's sound
  streamed in real time, 20 ms at a time as dictation sends it, through every
  backend a live stream can be opened on as this home is set up, then timed and
  graded.

  For each clip a row says how long the stream took to open (`open_ms`, which
  dictation hides by opening ahead), how long the first words took from the
  first sound sent (`first_ms`), and how long the text took to settle from the
  end of the sound (`final_ms`, `finish/1` to the stream's close). Its recall is
  `Eval.grade/2`'s, of the text `FermixCore.Transcription.LiveText` composes. A
  clip passes on recall, and where the plan sets a bar for a backend's
  settling, on that too (`verdict/4`): on-device speech within 500 ms, Stage 0's
  bar. A hosted backend's times are the network's, reported against no bar.

  The sound is each fixture's 16 kHz mono s16le copy (`pcm_path/1`, made from
  its MP3 with `afconvert -f WAVE -d LEI16@16000 -c 1` and the header removed),
  so nothing here decodes. A clip is bounded by its own length plus
  `@settle_ms`; past that its stream is stopped and the row fails as
  `:timeout`. One clip's failure is one failing row, never a raised run.

  Only `run/1` opens streams, so it is reached only from
  `mix fermix.eval.transcription --live`, never from `mix test`.
  """

  alias FermixCore.Transcription
  alias FermixCore.Transcription.Eval
  alias FermixCore.Transcription.LiveText
  alias FermixCore.Transcription.Segment
  alias FermixCore.Transcription.StreamSession

  # 20 ms of 16 kHz mono s16le, dictation's own frame.
  @frame_bytes 640
  @frame_ms 20
  @bytes_per_ms 32
  # How long a stream may take past the end of its sound to settle and close.
  @settle_ms 15_000
  # The bars the plan sets for how soon a backend's text is final.
  @settle_bars %{local: 500}

  @typedoc "One backend × clip row. `transcript` and `error` are exclusive."
  @type result :: %{
          backend: atom(),
          file: String.t(),
          transcript: String.t() | nil,
          recall: float(),
          open_ms: non_neg_integer() | nil,
          first_ms: non_neg_integer() | nil,
          final_ms: non_neg_integer() | nil,
          pass?: boolean(),
          error: term() | nil
        }

  @doc "The fixture's sound as 16 kHz mono s16le, beside its MP3."
  @spec pcm_path(Eval.fixture()) :: String.t()
  def pcm_path(%{path: path}) when is_binary(path), do: Path.rootname(path) <> ".pcm"

  @doc """
  Whether a clip passes: its recall clears `threshold`, and its text settled
  within the backend's bar where the plan sets one.
  """
  @spec verdict(atom(), float(), non_neg_integer() | nil, float()) :: boolean()
  def verdict(backend, recall, final_ms, threshold)
      when is_atom(backend) and is_float(recall) and is_float(threshold) do
    recall >= threshold and settled_in_time?(Map.get(@settle_bars, backend), final_ms)
  end

  @doc """
  Streams every fixture through every live backend (or only `opts[:backend]`)
  and grades each.

  Options: `:backend` (a backend name), `:threshold` (as `Eval.run/1`'s), and
  the test seams `:backends` (the `{name, module}` list, else
  `Transcription.live_ready_backends/0`) and `:realtime?` (false sends the
  sound without waiting between frames).
  """
  @spec run(keyword()) :: %{results: [result()], summary: Eval.summary()}
  def run(opts \\ []) when is_list(opts) do
    threshold = Keyword.get(opts, :threshold, Eval.default_threshold()) / 1
    backends = selected(opts)
    realtime? = Keyword.get(opts, :realtime?, true)

    results =
      for {name, module} <- backends,
          fixture <- Eval.fixtures(),
          do: clip(name, module, fixture, threshold, realtime?)

    %{results: results, summary: Eval.summarize(results, backends, threshold)}
  end

  defp selected(opts) do
    backends = Keyword.get_lazy(opts, :backends, &Transcription.live_ready_backends/0)

    case Keyword.get(opts, :backend) do
      nil -> backends
      name -> Enum.filter(backends, fn {backend, _module} -> backend == name end)
    end
  end

  defp clip(name, module, fixture, threshold, realtime?) do
    row = %{backend: name, file: Path.basename(pcm_path(fixture)), transcript: nil}

    case stream(module, File.read!(pcm_path(fixture)), realtime?) do
      {:ok, timed} ->
        recall = Eval.grade(timed.text, fixture.keywords).recall
        pass? = verdict(name, recall, timed.final_ms, threshold)

        row
        |> Map.merge(Map.take(timed, [:open_ms, :first_ms, :final_ms]))
        |> Map.merge(%{transcript: timed.text, recall: recall, pass?: pass?, error: nil})

      {:error, reason} ->
        times = %{open_ms: nil, first_ms: nil, final_ms: nil}
        Map.merge(row, Map.merge(times, %{recall: 0.0, pass?: false, error: reason}))
    end
  end

  defp stream(module, pcm, realtime?) do
    opened_at = now()

    with {:ok, session} <- Transcription.open_live(self(), backend: module) do
      watch = Process.monitor(session)
      started = now()
      pusher = Task.async(fn -> push_all(session, pcm, started, realtime?) end)
      deadline = started + div(byte_size(pcm), @bytes_per_ms) + @settle_ms
      heard = %{heard: LiveText.new(), first_at: nil, ended_at: nil}
      refs = %{pusher: pusher.ref, session: watch}
      collected = session |> collect(refs, heard, deadline) |> ended(pusher.ref, deadline)
      Process.demonitor(refs.session, [:flush])
      Task.shutdown(pusher, :brutal_kill)
      timed(collected, started - opened_at, started)
    end
  end

  # Each frame leaves on its own schedule from the start, so a slow push does
  # not stretch the clip; `finish/1` follows the last from the same process, so
  # it reaches the session after it.
  defp push_all(session, pcm, started, realtime?) do
    pcm
    |> frames()
    |> Enum.with_index()
    |> Enum.each(fn {frame, index} ->
      if realtime?, do: wait_until(started + index * @frame_ms)
      StreamSession.push_pcm(session, frame)
    end)

    StreamSession.finish(session)
    now()
  end

  # Whole frames, then whatever is left of the sound.
  defp frames(<<frame::binary-size(@frame_bytes), rest::binary>>), do: [frame | frames(rest)]
  defp frames(<<>>), do: []
  defp frames(tail), do: [tail]

  defp wait_until(at), do: Process.sleep(max(at - now(), 0))

  # A session that ends with nothing said is a failing row at once, not a wait
  # for the deadline and a stop of a process that is gone.
  defp collect(session, %{pusher: pusher, session: watch} = refs, acc, deadline) do
    receive do
      {:transcript_segment, ^session, %Segment{} = segment} ->
        collect(session, refs, heard(acc, segment), deadline)

      {^pusher, ended_at} ->
        collect(session, refs, %{acc | ended_at: ended_at}, deadline)

      {:transcript_audio_taken, ^session, _bytes} ->
        collect(session, refs, acc, deadline)

      {:transcript_stream_closed, ^session, _summary} ->
        {:ok, Map.put(acc, :closed_at, now())}

      {:transcript_stream_error, ^session, reason} ->
        {:error, reason}

      {:DOWN, ^watch, :process, ^session, reason} ->
        {:error, {:session_down, reason}}
    after
      max(deadline - now(), 0) ->
        StreamSession.stop(session)
        {:error, :timeout}
    end
  end

  # The close can overtake the pusher's word of when the sound ended, which it
  # sends just after `finish/1`.
  defp ended({:ok, %{ended_at: nil} = acc}, ref, deadline) do
    receive do
      {^ref, ended_at} -> {:ok, %{acc | ended_at: ended_at}}
    after
      max(deadline - now(), 0) -> {:error, :timeout}
    end
  end

  defp ended(collected, _ref, _deadline), do: collected

  defp heard(acc, %Segment{text: text} = segment) do
    first_at = if acc.first_at == nil and text != "", do: now(), else: acc.first_at
    %{acc | heard: LiveText.put(acc.heard, segment), first_at: first_at}
  end

  defp timed({:error, reason}, _open_ms, _started), do: {:error, reason}

  defp timed({:ok, acc}, open_ms, started) do
    {:ok,
     %{
       text: LiveText.text(acc.heard),
       open_ms: open_ms,
       first_ms: since(acc.first_at, started),
       final_ms: since(acc.closed_at, acc.ended_at)
     }}
  end

  defp since(nil, _from), do: nil
  defp since(_at, nil), do: nil
  defp since(at, from), do: max(at - from, 0)

  defp settled_in_time?(nil, _final_ms), do: true
  defp settled_in_time?(_bar, nil), do: false
  defp settled_in_time?(bar, final_ms), do: final_ms <= bar

  defp now, do: System.monotonic_time(:millisecond)
end
