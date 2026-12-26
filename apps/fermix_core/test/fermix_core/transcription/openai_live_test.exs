defmodule FermixCore.Transcription.OpenAILiveTest do
  # async: false: the scripted vendor socket reports to one registered name.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Transcription.LiveText
  alias FermixCore.Transcription.OpenAILive
  alias FermixCore.Transcription.Segment
  alias FermixCore.Transcription.StreamSession
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.VendorSocket
  alias FermixTestSupport.WatchedProcess

  @moduletag :capture_log

  @event "conversation.item.input_audio_transcription."
  @second :binary.copy(<<0, 0>>, 16_000)
  @arrival_ms 10_000

  setup do
    VendorSocket.observe!()
    :ok
  end

  defp open(opts \\ []) do
    test = self()
    opts = Keyword.merge([socket_mod: VendorSocket, agent: "live_dictation"], opts)

    opening =
      Task.async(fn -> OpenAILive.open(test, "https://api.openai.com/v1", "sk-test", opts) end)

    line = VendorSocket.accept()
    assert {:ok, session} = Task.await(opening, @arrival_ms)
    assert session == line.session
    assert {:text, setup} = VendorSocket.next_heard(line)
    {line, Jason.decode!(setup)}
  end

  defp words(line) do
    session = line.session
    assert_receive {:transcript_segment, ^session, %Segment{} = segment}, @arrival_ms
    segment
  end

  defp sent_audio(line) do
    assert {:audio_text, payload} = VendorSocket.next_heard(line)

    assert %{"type" => "input_audio_buffer.append", "audio" => audio} = Jason.decode!(payload)
    Base.decode64!(audio)
  end

  # Everything sent on the line up to the frame that ends the turn.
  defp audio_until_commit(line), do: line |> pieces_until_commit() |> IO.iodata_to_binary()

  defp pieces_until_commit(line) do
    case VendorSocket.next_heard(line) do
      {:audio_text, payload} ->
        [Base.decode64!(Jason.decode!(payload)["audio"]) | pieces_until_commit(line)]

      {:text, payload} ->
        assert Jason.decode!(payload) == %{"type" => "input_audio_buffer.commit"}
        []
    end
  end

  describe "the wire" do
    test "the connection names its intent and no model, with the key as a bearer token" do
      {line, _setup} = open()
      assert line.url == "wss://api.openai.com/v1/realtime?intent=transcription"
      assert line.headers == [{"Authorization", "Bearer sk-test"}]
    end

    test "the first frame picks the live model, 24 kHz audio and no turn detection" do
      {_line, setup} = open()

      assert setup == %{
               "type" => "session.update",
               "session" => %{
                 "type" => "transcription",
                 "audio" => %{
                   "input" => %{
                     "format" => %{"type" => "audio/pcm", "rate" => 24_000},
                     "transcription" => %{"model" => "gpt-live-transcribe", "delay" => "low"},
                     "turn_detection" => nil
                   }
                 }
               }
             }
    end

    test "audio is sent on as it comes, at 24 kHz" do
      {line, _setup} = open()
      StreamSession.push_pcm(line.session, @second)
      first = sent_audio(line)
      StreamSession.push_pcm(line.session, @second)
      StreamSession.finish(line.session)
      # Two seconds in at 16 kHz are two seconds out at 24 kHz.
      assert byte_size(first) + byte_size(audio_until_commit(line)) == 96_000
    end
  end

  describe "words" do
    test "they arrive while the audio does, and the final transcript replaces them" do
      {line, _setup} = open()
      StreamSession.push_pcm(line.session, @second)
      _audio = sent_audio(line)

      VendorSocket.says(line, %{type: @event <> "delta", item_id: "i", delta: "I want"})
      assert %Segment{text: "I want", final?: false} = first = words(line)
      VendorSocket.says(line, %{type: @event <> "delta", item_id: "i", delta: " two"})
      assert %Segment{text: "I want two", final?: false} = second = words(line)

      StreamSession.finish(line.session)
      _rest = audio_until_commit(line)
      VendorSocket.says(line, %{type: "input_audio_buffer.committed", item_id: "i"})

      VendorSocket.says(line, %{
        type: @event <> "completed",
        item_id: "i",
        transcript: "I want to."
      })

      assert %Segment{text: "I want to.", final?: true} = last = words(line)

      heard = Enum.reduce([first, second, last], LiveText.new(), &LiveText.put(&2, &1))
      assert LiveText.text(heard) == "I want to."

      session = line.session
      assert_receive {:transcript_stream_closed, ^session, %{dropped: 0}}, @arrival_ms
    end

    test "less than a commit's worth of audio closes without one" do
      {line, _setup} = open()
      ref = Process.monitor(line.session)
      StreamSession.push_pcm(line.session, :binary.copy(<<0, 0>>, 1_000))
      _audio = sent_audio(line)
      StreamSession.finish(line.session)

      session = line.session
      assert_receive {:transcript_stream_closed, ^session, _summary}, @arrival_ms
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}, @arrival_ms
      assert {:audio_text, _tail} = VendorSocket.next_heard(line)
      assert VendorSocket.next_heard(line) == :closed
    end

    test "audio after the finish is not sent past the commit" do
      {line, _setup} = open()
      StreamSession.push_pcm(line.session, @second)
      StreamSession.finish(line.session)
      _audio = audio_until_commit(line)
      StreamSession.push_pcm(line.session, @second)
      :ok = StreamSession.stop(line.session)
      assert VendorSocket.next_heard(line) == :closed
    end
  end

  describe "an uplink that stops draining" do
    # The window is 160,000 bytes of what is sent, so the fourth second waits.
    defp stalled do
      {line, _setup} = open(socket_mod: VendorSocket.Wedged)
      for _second <- 1..5, do: StreamSession.push_pcm(line.session, @second)
      sent = for _second <- 1..4, do: byte_size(sent_audio(line))
      assert Enum.sum(sent) >= 160_000
      line
    end

    test "the commit waits for the audio that is held, and goes after it" do
      line = stalled()
      StreamSession.finish(line.session)
      %{phase: :finishing} = :sys.get_state(line.session)
      send(line.session, {:transcription_ws, line.socket, {:sent, 160_000}})
      assert byte_size(audio_until_commit(line)) > 40_000
    end

    test "a window that never reopens ends the stream on its named deadline" do
      line = stalled()
      assert %{deadlines: %{stall: timer}} = :sys.get_state(line.session)
      assert Process.read_timer(timer)
      send(line.session, :send_stall)
      session = line.session

      assert_receive {:transcript_stream_error, ^session,
                      {:timeout, :transcription_ws_send_stall, _}},
                     @arrival_ms
    end

    test "the window that reopens ends the stall, and what was held goes in pieces" do
      line = stalled()
      StreamSession.push_pcm(line.session, @second)
      send(line.session, {:transcription_ws, line.socket, {:sent, 160_000}})
      assert %{deadlines: %{stall: nil}} = :sys.get_state(line.session)

      StreamSession.finish(line.session)
      pieces = pieces_until_commit(line)
      assert length(pieces) > 2
      assert Enum.all?(pieces, &(byte_size(&1) <= 32_000))
    end

    # A line that carries a little less than speech still owes many seconds of
    # words when somebody stops, and it is not stuck while they come.
    test "after the finish the deadline counts from the last thing that moved" do
      line = stalled()
      StreamSession.finish(line.session)
      finished = deadlines(line)

      send(line.session, {:transcription_ws, line.socket, {:sent, 100}})
      left = deadlines(line)
      assert started_over?(finished.stall, left.stall)
      assert started_over?(finished.drain, left.drain)

      VendorSocket.says(line, %{type: @event <> "delta", item_id: "i", delta: "I want"})
      heard = deadlines(line)
      assert started_over?(left.drain, heard.drain)

      # What says nothing of the words moves nothing.
      VendorSocket.says(line, %{type: "session.updated"})
      assert deadlines(line) == heard
    end

    defp deadlines(line), do: :sys.get_state(line.session).deadlines
    defp started_over?(before, now), do: Process.read_timer(before) == false and now != before
  end

  describe "how it fails" do
    defp failure(line) do
      session = line.session
      assert_receive {:transcript_stream_error, ^session, reason}, @arrival_ms
      {StreamSession.failure(reason), reason}
    end

    test "a refused key is told apart, as an event or as the close that names it" do
      {line, _setup} = open()

      VendorSocket.says(line, %{
        type: "error",
        error: %{type: "invalid_request_error", code: "invalid_api_key", message: "Incorrect key"}
      })

      assert {:refused, {:refused, "invalid_api_key"}} = failure(line)

      {line, _setup} = open()

      VendorSocket.hangs_up(line, %{
        reason: {:remote, 3000, "invalid_request_error.invalid_api_key"}
      })

      assert {:refused, _reason} = failure(line)
    end

    test "no credit and no access to the model are told apart, as an event or a close" do
      for {code, kind} <- [{"insufficient_quota", :no_credit}, {"model_not_found", :no_access}] do
        {line, _setup} = open()
        VendorSocket.says(line, %{type: "error", error: %{code: code, message: "SECRET"}})
        assert {^kind, {^kind, ^code}} = failure(line)

        {line, _setup} = open()
        VendorSocket.hangs_up(line, %{reason: {:remote, 3000, "invalid_request_error." <> code}})
        assert {^kind, {^kind, ^code}} = failure(line)
      end
    end

    # An empty balance and a limit reached each have a code, and may come with
    # the type they share.
    test "a balance or a limit used up is no credit, by its code or by its type" do
      for code <- ~w(credit_balance_exhausted organization_spend_limit_exceeded
                     project_spend_limit_exceeded api_key_spend_limit_exceeded
                     organization_usage_limit_exceeded a_limit_of_tomorrow) do
        error = %{code: code, type: "insufficient_quota", message: "SECRET"}
        assert {:no_credit, {:no_credit, ^code}} = failed_with(error)
      end

      assert {:no_credit, _reason} = failed_with(%{code: "credit_balance_exhausted"})
    end

    defp failed_with(error) do
      {line, _setup} = open()
      VendorSocket.says(line, %{type: "error", error: error})
      failure(line)
    end

    test "any other error is OpenAI's code for it and none of its words" do
      for {error, said} <- [
            {%{code: "rate_limit_exceeded", message: "SECRET"}, "rate_limit_exceeded"},
            {%{type: "server_error", message: "SECRET"}, "server_error"},
            {%{code: "SECRET words, not a code", message: "SECRET"}, "error"}
          ],
          type <- ["error", @event <> "failed"] do
        {line, _setup} = open()
        VendorSocket.says(line, %{type: type, item_id: "i", error: error})
        assert {:failed, {:vendor_error, ^said}} = failure(line)
      end
    end

    test "a cut connection is lost, before the finish and after it, and is not redialled" do
      {line, _setup} = open()
      VendorSocket.hangs_up(line, %{reason: {:remote, 1006, ""}})
      assert {:lost, {:reconnect_exhausted, _status}} = failure(line)

      {line, _setup} = open()
      StreamSession.push_pcm(line.session, @second)
      StreamSession.finish(line.session)
      _audio = audio_until_commit(line)
      VendorSocket.hangs_up(line, %{reason: {:remote, :normal}})
      assert {:lost, {:drain_interrupted, _status}} = failure(line)
      refute_received {:vendor_dial, _session, _ref, _url, _headers}
    end

    test "a final transcript that never comes fails on the named deadline" do
      {line, _setup} = open()
      StreamSession.push_pcm(line.session, @second)
      StreamSession.finish(line.session)
      _audio = audio_until_commit(line)
      send(line.session, :drain_timeout)
      assert {:lost, {:timeout, :transcription_ws_close_drain, _ms}} = failure(line)
    end

    test "one that is still coming after two minutes fails on that limit's name" do
      {line, _setup} = open()
      StreamSession.push_pcm(line.session, @second)
      StreamSession.finish(line.session)
      send(line.session, :drain_total)
      assert {:lost, {:timeout, :transcription_ws_drain_total, 120_000}} = failure(line)
    end

    test "frames that cannot be read are counted, and a few too many end it" do
      {line, _setup} = open()
      for _frame <- 1..5, do: VendorSocket.says(line, "{not json")
      assert %{malformed: 5} = :sys.get_state(line.session)
      VendorSocket.says(line, %{type: @event <> "delta"})
      assert {:failed, {:protocol_error, _detail}} = failure(line)
    end
  end

  test "the consumer's end is the session's" do
    test = self()
    consumer = spawn(fn -> Process.sleep(:infinity) end)

    spawn_link(fn ->
      send(
        test,
        OpenAILive.open(consumer, "https://api.openai.com/v1", "k", socket_mod: VendorSocket)
      )
    end)

    line = VendorSocket.accept()
    session = line.session
    assert_receive {:ok, ^session}, @arrival_ms
    ref = WatchedProcess.monitor!(session)
    Process.exit(consumer, :kill)
    assert_receive {:DOWN, ^ref, :process, ^session, :normal}, @arrival_ms
  end

  # Its timers are fired by the messages they would send, never waited for.
  describe "a stream that waits" do
    @call [:fermix, :provider, :call]

    defp waiting(id \\ "live_dictation_openai_waits") do
      TelemetryCapture.attach([@call], session_id: id)
      {line, setup} = open(wait?: true, session_id: id)
      assert setup["type"] == "session.update"
      line
    end

    # The deadline that is running now: what it says, and how long it was given.
    defp beat(line) do
      %{beat: {token, timer}} = :sys.get_state(line.session)
      {token, Process.read_timer(timer)}
    end

    defp pinged(line) do
      {token, _left} = beat(line)
      send(line.session, {:ping, token})
      assert VendorSocket.next_heard(line) == :ping
    end

    defp alive(line) do
      session = line.session
      assert_receive {:transcript_stream_alive, ^session}, @arrival_ms
    end

    defp gone(line, told \\ :nothing) do
      session = line.session
      ref = Process.monitor(session)
      assert_receive {:DOWN, ^ref, :process, ^session, _reason}, @arrival_ms
      assert VendorSocket.next_heard(line) == :closed

      if told == :nothing,
        do: refute_received({:transcript_stream_error, ^session, _reason}),
        else: assert_received({:transcript_stream_error, ^session, ^told})

      refute_received {:transcript_stream_closed, ^session, _summary}
      refute_received {:telemetry, @call, _measurements, _metadata}
    end

    test "asks every 15 seconds for a sign of life, and tells its consumer of each" do
      line = waiting()

      for _round <- 1..2 do
        {_token, left} = beat(line)
        assert left in 5_001..15_000
        pinged(line)
        {_token, left} = beat(line)
        assert left <= 5_000
        VendorSocket.pongs(line)
        alive(line)
      end
    end

    test "with no answer it fails as that, and there was no call to trace" do
      line = waiting()
      pinged(line)
      {token, _left} = beat(line)
      send(line.session, {:unanswered, token})
      gone(line, :unanswered)
      assert StreamSession.failure(:unanswered) == :lost
    end

    test "a deadline that was overtaken is nothing" do
      line = waiting()
      {ping, _left} = beat(line)
      pinged(line)
      {unanswered, _left} = beat(line)
      VendorSocket.pongs(line)
      alive(line)
      send(line.session, {:ping, ping})
      send(line.session, {:unanswered, unanswered})
      {_token, left} = beat(line)
      assert left > 5_000
      refute_received {:vendor_heard, _socket, _what}
    end

    test "whatever else ends it is told as ever, and there was no call to trace" do
      line = waiting()
      VendorSocket.says(line, %{type: "error", error: %{code: "invalid_api_key"}})
      gone(line, {:refused, "invalid_api_key"})

      line = waiting()
      VendorSocket.hangs_up(line, %{reason: {:remote, :closed}})
      gone(line, {:reconnect_exhausted, %{reason: {:remote, :closed}}})
    end

    test "sound that comes before it begins is not sent, nor kept for when it does" do
      line = waiting()
      StreamSession.push_pcm(line.session, @second)
      :ok = StreamSession.finish(line.session)
      assert %{phase: :waiting, audio_bytes: 0} = :sys.get_state(line.session)
      refute_received {:vendor_heard, _socket, _what}

      :ok = StreamSession.begin(line.session)
      StreamSession.push_pcm(line.session, binary_part(@second, 0, 16_000))
      :ok = StreamSession.finish(line.session)
      assert byte_size(audio_until_commit(line)) == 24_000
    end

    test "one that is not wanted any more is gone without a word" do
      line = waiting()
      :ok = StreamSession.release(line.session)
      gone(line)

      line = waiting()
      :ok = StreamSession.stop(line.session)
      gone(line)
    end

    test "once it begins it is any live stream, and its time counts from there" do
      id = "live_dictation_openai_begun"
      line = waiting(id)
      {token, _left} = beat(line)
      an_hour = 3_600_000
      :sys.replace_state(line.session, &%{&1 | started_at_ms: &1.started_at_ms - an_hour})

      :ok = StreamSession.begin(line.session)
      StreamSession.push_pcm(line.session, @second)
      # It asks for no more signs of life.
      send(line.session, {:ping, token})
      VendorSocket.pongs(line)
      StreamSession.finish(line.session)
      assert byte_size(audio_until_commit(line)) == 48_000

      VendorSocket.says(line, %{
        type: @event <> "completed",
        item_id: "i",
        transcript: "Tell Anna."
      })

      assert %Segment{text: "Tell Anna.", final?: true} = words(line)
      session = line.session
      assert_receive {:transcript_stream_closed, ^session, _summary}, @arrival_ms
      refute_received {:transcript_stream_alive, ^session}
      assert_receive {:telemetry, @call, measured, %{session_id: ^id}}, @arrival_ms
      assert measured.duration_ms < an_hour
    end

    test "one that was not told to wait never asks" do
      {line, _setup} = open()
      assert %{phase: :streaming, beat: nil} = :sys.get_state(line.session)
    end
  end

  describe "what is private" do
    test "no word and no error of the vendor's is in a log line or the trace" do
      telemetry = Application.get_env(:fermix_core, :telemetry)
      on_exit(fn -> restore(:telemetry, telemetry) end)
      Application.put_env(:fermix_core, :telemetry, capture_content: true)
      id = "live_dictation_openai_private"
      TelemetryCapture.attach([[:fermix, :provider, :call]], session_id: id)

      log =
        capture_log(fn ->
          {line, _setup} = open(session_id: id)
          VendorSocket.says(line, %{type: @event <> "delta", delta: "SECRET words"})
          VendorSocket.says(line, ~s({"type":"SECRET))
          _words = words(line)
          VendorSocket.says(line, %{type: "error", error: %{code: "x", message: "SECRET"}})
          _failure = failure(line)
        end)

      refute log =~ "SECRET"
      assert log =~ "undecodable"

      assert_receive {:telemetry, _event, _measurements, %{session_id: ^id} = metadata},
                     @arrival_ms

      assert metadata.model == "gpt-live-transcribe"
      assert metadata.error_summary =~ "dictation_failed"
      refute inspect(metadata) =~ "SECRET"
    end

    test "a crash report shows neither the audio nor the words" do
      {line, _setup} = open()

      log =
        capture_log(fn ->
          ref = Process.monitor(line.session)
          VendorSocket.says(line, %{type: @event <> "delta", delta: "SECRET words"})
          _words = words(line)
          GenServer.cast(line.session, {:push_pcm, :no_audio})
          session = line.session
          assert_receive {:DOWN, ^ref, :process, ^session, _crash}, @arrival_ms
        end)

      assert log =~ "private"
      assert log =~ "handle_cast/2"
      refute log =~ "SECRET"
      refute log =~ "sk-test"
    end
  end

  defp restore(key, nil), do: Application.delete_env(:fermix_core, key)
  defp restore(key, value), do: Application.put_env(:fermix_core, key, value)
end
