defmodule FermixCore.Transcription.Local.StreamSessionTest do
  # async: true — each case owns its own sidecar process, pack folder and
  # consumer mailbox, and pins its telemetry to an id of its own.
  use ExUnit.Case, async: true

  alias FermixCore.Transcription.LiveText
  alias FermixCore.Transcription.Local.StreamSession
  alias FermixCore.Transcription.Outbox
  alias FermixCore.Transcription.Segment
  alias FermixCore.Transcription.StreamSession, as: Contract
  alias FermixTestSupport.FakeStt
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.WatchedProcess

  # 100 ms of s16le/16 kHz/mono silence: 1 600 samples, 3 200 bytes.
  @pcm :binary.copy(<<0, 0>>, 1_600)

  # The suite's arrival bound, and a grace short enough that a sidecar which
  # never answers `shutdown` is killed well within it.
  @arrival_ms 10_000
  @short_grace [shutdown_grace_ms: 200]

  # A stream that settles one stretch of speech.
  @settled [
    %{"text" => "The quick brown fox.", "t0_ms" => 280, "t1_ms" => 1600, "final" => true}
  ]

  describe "a stream (open_stream)" do
    test "tells the sidecar its language and that it is not live" do
      {:ok, session} = StreamSession.open(self(), opts(pack!(mode: "echo"), language: "uk"))
      Contract.push_pcm(session, @pcm)
      Contract.finish(session)

      assert_receive {:transcript_segment, ^session, %Segment{text: text}}, 2_000
      assert text =~ "language=uk live=false pcm=3200 "
      assert_receive {:transcript_stream_closed, ^session, %{segments: 1, dropped: 0}}, 2_000
    end

    test "delivers each settled stretch and a close summary on finish" do
      {:ok, session} = StreamSession.open(self(), opts(pack!(segments: @settled)))
      ref = Process.monitor(session)

      Contract.push_pcm(session, @pcm)
      Contract.finish(session)

      assert_receive {:transcript_segment, ^session, segment}, 2_000

      assert segment == %Segment{
               text: "The quick brown fox.",
               t0_ms: 280,
               t1_ms: 1600,
               final?: true,
               join?: false
             }

      assert_receive {:transcript_stream_closed, ^session, %{segments: 1, dropped: 0}}, 2_000
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}, 2_000
    end

    test "takes no acknowledgement: only a live stream answers a push" do
      {:ok, session} = StreamSession.open(self(), opts(pack!(segments: @settled)))
      Contract.push_pcm(session, @pcm)
      Contract.finish(session)

      assert_receive {:transcript_stream_closed, ^session, _summary}, 2_000
      refute_received {:transcript_audio_taken, ^session, _bytes}
    end

    test "leaves out a settled stretch with no words" do
      empty = [%{"text" => "", "t0_ms" => 0, "t1_ms" => 0, "final" => true}]
      {:ok, session} = StreamSession.open(self(), opts(pack!(segments: empty ++ @settled)))
      Contract.finish(session)

      assert_receive {:transcript_segment, ^session, %Segment{text: "The quick brown fox."}},
                     2_000

      assert_receive {:transcript_stream_closed, ^session, %{segments: 1}}, 2_000
      refute_received {:transcript_segment, ^session, %Segment{text: ""}}
    end

    test "splits a push larger than one audio frame across frames" do
      {:ok, session} = StreamSession.open(self(), opts(pack!(mode: "echo")))

      Contract.push_pcm(session, :binary.copy(<<0, 0>>, 49_152))
      Contract.finish(session)

      assert_receive {:transcript_segment, ^session, %Segment{text: text}}, 2_000
      assert text =~ "pcm=98304 "
    end

    test "carries a partial sample across pushes and drops one left at the finish" do
      {:ok, session} = StreamSession.open(self(), opts(pack!(mode: "echo")))

      Contract.push_pcm(session, <<1, 2, 3>>)
      Contract.push_pcm(session, <<4, 5, 6>>)
      Contract.push_pcm(session, <<7>>)
      Contract.finish(session)

      assert_receive {:transcript_segment, ^session, %Segment{text: text}}, 2_000
      assert text =~ "pcm=6 "
    end

    test "a sidecar that dies mid-stream is terminal, never retried" do
      {:ok, session} = StreamSession.open(self(), opts(pack!(mode: "die")))
      ref = Process.monitor(session)

      Contract.push_pcm(session, @pcm)

      assert_receive {:transcript_stream_error, ^session, {:sidecar_exit, 3}}, 2_000
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}, 2_000
      refute_received {:transcript_stream_closed, ^session, _summary}
    end

    # The stand-in closes its input and stays up: the write meets a closed pipe,
    # the port exits with no exit status, and the sidecar is still running.
    test "a sidecar that closed its input ends the stream, and its process is killed" do
      {:ok, session} = StreamSession.open(self(), opts(pack!(mode: "gone"), @short_grace))
      ref = Process.monitor(session)
      os_pid = :sys.get_state(session).sidecar.os_pid

      Contract.push_pcm(session, @pcm)

      assert_receive {:transcript_stream_error, ^session, {:sidecar_exit, :epipe}}, @arrival_ms
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}, @arrival_ms
      assert eventually_dead(os_pid, @arrival_ms)
    end

    # A push of two frames: the second write finds the port already closed,
    # before its exit reaches the session, and the sidecar is still killed.
    test "a sidecar that closed its input under a burst of writes is killed too" do
      {:ok, session} = StreamSession.open(self(), opts(pack!(mode: "gone"), @short_grace))
      ref = Process.monitor(session)
      os_pid = :sys.get_state(session).sidecar.os_pid

      Contract.push_pcm(session, :binary.copy(@pcm, 30))

      assert_receive {:transcript_stream_error, ^session, {:sidecar_exit, _why}}, @arrival_ms
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}, @arrival_ms
      assert eventually_dead(os_pid, @arrival_ms)
    end

    # The stand-in stops reading: its pipe fills far past what the port holds,
    # and the session, which never waits on a write, still answers.
    test "a sidecar that stops reading cannot hold the session: stop still answers" do
      {:ok, session} = StreamSession.open(self(), opts(pack!(mode: "stuck"), @short_grace))
      ref = Process.monitor(session)
      os_pid = :sys.get_state(session).sidecar.os_pid

      for _push <- 1..100, do: Contract.push_pcm(session, @pcm)

      assert Contract.stop(session) == :ok
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}, @arrival_ms
      assert eventually_dead(os_pid, @arrival_ms)
    end

    test "a sidecar that stops reading ends the stream once 30 seconds wait for it" do
      {:ok, session} = StreamSession.open(self(), opts(pack!(mode: "stuck"), @short_grace))
      ref = Process.monitor(session)
      second = :binary.copy(<<0, 0>>, 16_000)

      for _push <- 1..40, do: Contract.push_pcm(session, second)

      held = Outbox.buffer_max_bytes()
      assert_receive {:transcript_stream_error, ^session, {:audio_backlog, ^held}}, @arrival_ms
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}, @arrival_ms
    end

    # The stand-in reads nothing for a second after the stream starts, then
    # counts what arrived: everything held meanwhile reaches it, in order, and
    # the end of the stream after it.
    test "what a slow sidecar could not take yet reaches it whole, before the end" do
      pack = pack!(mode: "late")
      {:ok, session} = StreamSession.open(self(), opts(pack, flush_timeout_ms: @arrival_ms))

      for _push <- 1..100, do: Contract.push_pcm(session, @pcm)
      Contract.finish(session)

      assert_receive {:transcript_segment, ^session, %Segment{text: text}}, @arrival_ms
      assert text =~ "pcm=#{100 * byte_size(@pcm)} "
      assert_receive {:transcript_stream_closed, ^session, %{segments: 1}}, @arrival_ms
    end

    test "a stream_start refusal fails the open call, leaving no session behind" do
      assert StreamSession.open(self(), opts(pack!(mode: "error"))) ==
               {:error, {:sidecar_error, "decode_failed", "unsupported container: audio/amr"}}
    end

    test "a sidecar that never handshakes trips the hello deadline" do
      assert {:error, {:timeout, :stt_sidecar_hello, 300}} =
               StreamSession.open(self(), opts(pack!(mode: "hang_hello"), hello_timeout_ms: 300))
    end

    test "stop/1 aborts synchronously without a close summary" do
      {:ok, session} = StreamSession.open(self(), opts(pack!()))
      ref = Process.monitor(session)

      assert Contract.stop(session) == :ok
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}, 2_000
      refute_received {:transcript_stream_closed, ^session, _summary}
    end

    test "the session dies silently with its consumer" do
      pack = pack!()
      session = in_consumer(fn -> StreamSession.open(self(), opts(pack)) end)
      ref = WatchedProcess.monitor!(session.pid)
      Process.exit(session.consumer, :kill)

      assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 2_000
    end

    test "emits one provider-call span for the whole stream, under its pack" do
      session_id = "stt-local-stream-#{System.unique_integer([:positive])}"
      TelemetryCapture.attach([[:fermix, :provider, :call]], session_id: session_id)

      {:ok, session} =
        StreamSession.open(self(), opts(pack!(segments: @settled), session_id: session_id))

      Contract.push_pcm(session, @pcm)
      Contract.finish(session)

      assert_receive {:transcript_stream_closed, ^session, _summary}, 2_000
      assert_receive {:telemetry, _event, measurements, metadata}, 2_000

      assert metadata.provider == :local
      assert metadata.model == "tinyasr/fake-pack"
      assert metadata.purpose == :transcription
      assert metadata.status == :ok
      assert metadata.tokens == %{}
      assert is_integer(measurements.duration_ms)
    end

    # A consumer crash is the one terminal where post-mortem tracing matters
    # most: nobody is left to report the stream, so only the span says why it
    # ended.
    test "a consumer death still reports the stream's terminal span" do
      session_id = "stt-local-consumer-down-#{System.unique_integer([:positive])}"
      TelemetryCapture.attach([[:fermix, :provider, :call]], session_id: session_id)
      pack = pack!()

      session =
        in_consumer(fn -> StreamSession.open(self(), opts(pack, session_id: session_id)) end)

      ref = WatchedProcess.monitor!(session.pid)
      Process.exit(session.consumer, :kill)

      assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 2_000
      assert_receive {:telemetry, _event, _measurements, metadata}, 2_000
      assert metadata.status == :error
      assert metadata.error_summary =~ "consumer_down"
    end
  end

  describe "a live stream" do
    test "tells the sidecar it is live" do
      {:ok, session} = StreamSession.open(self(), live(pack!(mode: "echo")))
      Contract.push_pcm(session, @pcm)
      Contract.finish(session)

      assert_receive {:transcript_segment, ^session, %Segment{text: text}}, 2_000
      assert text =~ "language=en live=true pcm=3200 "
    end

    test "answers every push with the bytes it took, a partial sample included" do
      {:ok, session} = StreamSession.open(self(), live(pack!(mode: "echo")))

      Contract.push_pcm(session, @pcm)
      Contract.push_pcm(session, <<1, 2, 3>>)

      assert_receive {:transcript_audio_taken, ^session, 3_200}, 2_000
      assert_receive {:transcript_audio_taken, ^session, 3}, 2_000
    end

    # One row each of the protocol's event table: a guess, a later guess at the
    # same stretch, a take-back, the settled stretch, and a next stretch whose
    # first word joins the text before it, guessed and then settled.
    test "forwards the sidecar's segments as they are, and they compose one text" do
      segments = [
        %{"text" => "The quick", "t0_ms" => 280, "t1_ms" => 900, "final" => false},
        %{"text" => "The quick brown", "t0_ms" => 280, "t1_ms" => 1200, "final" => false},
        %{"text" => "", "t0_ms" => 280, "t1_ms" => 280, "final" => false},
        %{"text" => "The quick brown fox.", "t0_ms" => 280, "t1_ms" => 1600, "final" => true},
        %{"text" => "世", "t0_ms" => 1700, "t1_ms" => 1900, "final" => false, "join" => true},
        %{"text" => "世界", "t0_ms" => 1700, "t1_ms" => 2000, "final" => true, "join" => true}
      ]

      {:ok, session} = StreamSession.open(self(), live(pack!(segments: segments)))
      Contract.finish(session)

      heard = receive_segments(session, 6)

      assert Enum.map(heard, &{&1.text, &1.t0_ms, &1.final?, &1.join?}) == [
               {"The quick", 280, false, false},
               {"The quick brown", 280, false, false},
               {"", 280, false, false},
               {"The quick brown fox.", 280, true, false},
               {"世", 1700, false, true},
               {"世界", 1700, true, true}
             ]

      assert Enum.reduce(heard, LiveText.new(), &LiveText.put(&2, &1)) |> LiveText.text() ==
               "The quick brown fox.世界"

      assert_receive {:transcript_stream_closed, ^session, %{segments: 6}}, 2_000
    end

    test "a stretch settled with no words takes back its guess" do
      segments = [
        %{"text" => "uh", "t0_ms" => 400, "t1_ms" => 600, "final" => false},
        %{"text" => "", "t0_ms" => 400, "t1_ms" => 400, "final" => true}
      ]

      {:ok, session} = StreamSession.open(self(), live(pack!(segments: segments)))
      Contract.finish(session)

      [guess, take_back] = receive_segments(session, 2)
      assert guess.text == "uh"
      assert %Segment{text: "", t0_ms: 400, final?: false} = take_back

      assert LiveText.new() |> LiveText.put(guess) |> LiveText.put(take_back) |> LiveText.text() ==
               ""
    end

    test "a segment that breaks the protocol's rules ends the stream" do
      backwards = [%{"text" => "no", "t0_ms" => 900, "t1_ms" => 100, "final" => true}]
      {:ok, session} = StreamSession.open(self(), live(pack!(segments: backwards)))
      Contract.finish(session)

      assert_receive {:transcript_stream_error, ^session,
                      {:protocol_error, {:malformed_segment, "s1"}}},
                     2_000
    end
  end

  describe "a live stream that waits" do
    test "takes no audio until it begins, and none is acknowledged" do
      {:ok, session} = StreamSession.open(self(), waiting(pack!(mode: "echo")))

      Contract.push_pcm(session, @pcm)
      assert %{phase: :waiting} = :sys.get_state(session)
      refute_received {:transcript_audio_taken, ^session, _bytes}

      Contract.begin(session)
      Contract.push_pcm(session, @pcm)
      Contract.finish(session)

      assert_receive {:transcript_audio_taken, ^session, 3_200}, 2_000
      assert_receive {:transcript_segment, ^session, %Segment{text: text}}, 2_000
      assert text =~ "live=true pcm=3200 "
    end

    test "asks the sidecar for a sign of life, and passes each one on" do
      {:ok, session} = StreamSession.open(self(), waiting(pack!()))
      {token, delay} = beat(session)
      assert delay > 14_000 and delay <= 15_000

      send(session, {:ping, token})

      assert_receive {:transcript_stream_alive, ^session}, 2_000
      {_next, delay} = beat(session)
      assert delay > 14_000 and delay <= 15_000
    end

    test "fails as unanswered when no sign of life comes, without a provider call" do
      session_id = "stt-local-unanswered-#{System.unique_integer([:positive])}"
      TelemetryCapture.attach([[:fermix, :provider, :call]], session_id: session_id)

      {:ok, session} =
        StreamSession.open(self(), waiting(pack!(mode: "quiet"), session_id: session_id))

      ref = Process.monitor(session)
      {ping, _delay} = beat(session)
      send(session, {:ping, ping})
      {unanswered, delay} = beat(session)
      assert delay > 4_000 and delay <= 5_000

      send(session, {:unanswered, unanswered})

      assert_receive {:transcript_stream_error, ^session, :unanswered}, 2_000
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}, 2_000
      refute_received {:telemetry, _event, _measurements, _metadata}
    end

    test "release ends it without a word and without a provider call" do
      session_id = "stt-local-release-#{System.unique_integer([:positive])}"
      TelemetryCapture.attach([[:fermix, :provider, :call]], session_id: session_id)
      {:ok, session} = StreamSession.open(self(), waiting(pack!(), session_id: session_id))
      ref = Process.monitor(session)

      Contract.release(session)

      assert_receive {:DOWN, ^ref, :process, ^session, :normal}, 2_000
      refute_received {:transcript_stream_closed, ^session, _summary}
      refute_received {:transcript_stream_error, ^session, _reason}
      refute_received {:telemetry, _event, _measurements, _metadata}
    end

    test "a sign of life that arrives after it began changes nothing" do
      {:ok, session} = StreamSession.open(self(), waiting(pack!(segments: @settled)))
      {token, _delay} = beat(session)
      send(session, {:ping, token})
      Contract.begin(session)
      Contract.finish(session)

      assert_receive {:transcript_segment, ^session, %Segment{final?: true}}, 2_000
      assert_receive {:transcript_stream_closed, ^session, %{segments: 1}}, 2_000
    end
  end

  defp beat(session) do
    %{beat: {token, timer}} = :sys.get_state(session)
    {token, Process.read_timer(timer)}
  end

  defp receive_segments(session, count) do
    for _n <- 1..count do
      assert_receive {:transcript_segment, ^session, segment}, 2_000
      segment
    end
  end

  # A consumer of its own, started by the test, that opens a session and waits.
  defp in_consumer(open) do
    test_pid = self()

    consumer =
      spawn(fn ->
        {:ok, session} = open.()
        send(test_pid, {:session, session})

        receive do
          :never -> :ok
        end
      end)

    assert_receive {:session, pid}, 2_000
    %{consumer: consumer, pid: pid}
  end

  defp pack!(opts \\ []) do
    pack = FakeStt.pack!(Keyword.put_new(opts, :name, "fake-pack"))
    on_exit(fn -> FakeStt.remove!(pack) end)
    pack
  end

  defp opts(pack, extra \\ []) do
    Keyword.merge(
      [
        binary_path: FakeStt.binary(),
        pack: pack,
        language: "en",
        live?: false,
        os: {:unix, :linux},
        hello_timeout_ms: 2_000,
        flush_timeout_ms: 2_000
      ],
      extra
    )
  end

  # The probe observes liveness and never causes it: `kill -0` signals nothing.
  defp eventually_dead(os_pid, budget_ms) do
    deadline = System.monotonic_time(:millisecond) + budget_ms
    poll_dead(os_pid, deadline)
  end

  defp poll_dead(os_pid, deadline) do
    cond do
      not alive?(os_pid) -> true
      System.monotonic_time(:millisecond) >= deadline -> false
      true -> Process.sleep(25) && poll_dead(os_pid, deadline)
    end
  end

  defp alive?(os_pid) do
    {_out, status} =
      System.cmd("kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true)

    status == 0
  end

  defp live(pack, extra \\ []), do: opts(pack, Keyword.put(extra, :live?, true))
  defp waiting(pack, extra \\ []), do: live(pack, Keyword.put(extra, :wait?, true))
end
