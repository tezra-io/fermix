defmodule FermixChannels.Companion.DictationTest do
  @moduledoc """
  One live dictation, with this test as its connection and a scripted vendor
  behind the real stream session: held sound, words revised and settled, every
  end the protocol names, and each bound at its edge. No socket is opened and
  no key is needed.
  """
  # async: false: the scripted vendor reports to one registered name, and which
  # providers have a key is app env.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixChannels.Companion.Dictation
  alias FermixChannels.Companion.DictationEnd
  alias FermixCore.Companion.Protocol
  alias FermixCore.Transcription.Deepgram
  alias FermixCore.Transcription.OpenAI
  alias FermixCore.Transcription.XAI
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.VendorSocket

  @moduletag :capture_log

  @arrival_ms 10_000
  @event "conversation.item.input_audio_transcription."
  # One second of sound, the most one `dictation_audio` carries.
  @second_bytes 32_000
  @second Base.encode64(:binary.copy(<<0, 0>>, 16_000))

  setup do
    VendorSocket.observe!()
    providers = Application.get_env(:fermix_core, :providers)
    transcription = Application.get_env(:fermix_core, :transcription)
    Application.put_env(:fermix_core, :providers, [])
    choose(:openai)

    on_exit(fn ->
      restore(:providers, providers)
      restore(:transcription, transcription)
    end)

    :ok
  end

  describe "a dictation" do
    test "is started before the provider is connected, and what was said meanwhile is not lost" do
      dictation = start()

      assert_event(dictation, %{
        "t" => "dictation_started",
        "dictation_id" => "d1",
        "provider" => "OpenAI"
      })

      :ok = Dictation.audio(dictation, @second)
      :ok = Dictation.audio(dictation, @second)
      :ok = Dictation.finish(dictation)
      line = VendorSocket.accept()
      # Two seconds at 16 kHz are two seconds at the 24 kHz OpenAI takes.
      assert audio_until_commit(line) == 96_000
      says(line, "completed", "Tell Anna.")

      assert_event(dictation, %{
        "t" => "dictation_text",
        "dictation_id" => "d1",
        "text" => "Tell Anna."
      })

      assert_over(dictation, "done")
    end

    test "words are the whole text each time, revised until they are settled" do
      {dictation, line} = running()
      :ok = Dictation.audio(dictation, @second)

      says(line, "delta", "Tell Ana")
      assert_text(dictation, "Tell Ana")
      says(line, "delta", " I am late")
      assert_text(dictation, "Tell Ana I am late")

      :ok = Dictation.finish(dictation)
      _sent = audio_until_commit(line)
      says(line, "completed", "Tell Anna I’m late.")
      assert_text(dictation, "Tell Anna I’m late.")
      assert_over(dictation, "done")
    end

    test "SpaceXAI's last words land, and its own end is a clean one" do
      dictation = started(stream: [backend: XAI, api_key: "k", socket_mod: VendorSocket])
      line = VendorSocket.accept()
      VendorSocket.says(line, %{type: "transcript.created"})
      stopped(dictation, line, "audio.done")

      VendorSocket.says(line, %{
        type: "transcript.partial",
        text: "Tell Anna.",
        is_final: true,
        speech_final: true,
        start: 0.1,
        duration: 0.8,
        words: []
      })

      VendorSocket.says(line, %{type: "transcript.done", text: ""})
      assert_text(dictation, "Tell Anna.")
      assert_over(dictation, "done")
    end

    test "Deepgram's last words land, and its closing the connection is a clean end" do
      dictation = started(stream: [backend: Deepgram, api_key: "k", socket_mod: VendorSocket])
      line = VendorSocket.accept()
      stopped(dictation, line, "CloseStream")

      VendorSocket.says(line, %{
        type: "Results",
        is_final: true,
        start: 0.1,
        duration: 0.8,
        channel: %{alternatives: [%{transcript: "Tell Anna."}]}
      })

      VendorSocket.hangs_up(line, %{reason: {:remote, 1000, ""}})
      assert_text(dictation, "Tell Anna.")
      assert_over(dictation, "done")
    end

    test "with nothing said ends with no text" do
      {dictation, _line} = running()
      :ok = Dictation.finish(dictation)
      assert_over(dictation, "done")
    end

    # A slow reader holds back one text, never a queue of them, and never sees
    # an older one after a newer.
    test "a text the connection has not written holds back the next, and only the newest goes on" do
      {dictation, line} = running()

      for words <- ["one", " two", " three"], do: says(line, "delta", words)
      settle(line, dictation)
      assert_receive {:companion_dictation, ^dictation, %{"text" => "one"}}, @arrival_ms
      refute_received {:companion_dictation, ^dictation, _held}

      :ok = Dictation.written(dictation)
      assert_receive {:companion_dictation, ^dictation, %{"text" => "one two three"}}, @arrival_ms
      :ok = Dictation.written(dictation)
      _state = :sys.get_state(dictation)
      refute_received {:companion_dictation, ^dictation, _nothing_new}
    end

    test "the last words go before the end, written or not" do
      {dictation, line} = running()
      for words <- ["one", " two"], do: says(line, "delta", words)
      VendorSocket.hangs_up(line, %{reason: {:remote, :closed}})

      assert_receive {:companion_dictation, ^dictation, %{"text" => "one"}}, @arrival_ms
      assert_receive {:companion_dictation, ^dictation, %{"text" => "one two"}}, @arrival_ms
      assert_over(dictation, "provider_unreachable")
    end
  end

  describe "a provider that is not ready" do
    # The sentences of a choice that cannot dictate, and the two of no choice at
    # all. The other provider is offered, never used. Speech on the computer is
    # asked on a machine with a build (`:pinned`) or with none (`:unpinned`).
    for {title, chosen, keys, machine, reason, message} <- [
          {"no key, and none elsewhere", :openai, [], :unpinned, "not_configured",
           "Dictation uses OpenAI, and it has no key yet. Add one in Voice settings."},
          {"no key, and SpaceXAI has one", :openai, [xai_api_key: "k"], :unpinned,
           "not_configured",
           "Dictation uses OpenAI, and it has no key yet. Add one in Voice settings, " <>
             "or choose SpaceXAI there under Dictation, which has a key."},
          {"speech on the computer, still to be installed", :local, [], :pinned, "not_configured",
           "Dictation's speech is still being installed. " <>
             "Try again once Voice settings shows it is ready."},
          {"speech on the computer with no build, and no other has a key", :local, [], :unpinned,
           "not_configured",
           "Dictation's speech has no build for the computer Fermix runs on. " <>
             "Choose another provider under Dictation in Voice settings."},
          {"speech on the computer with no build, and SpaceXAI has a key", :local,
           [xai_api_key: "k"], :unpinned, "not_configured",
           "Dictation's speech has no build for the computer Fermix runs on. " <>
             "Choose SpaceXAI, which has a key, under Dictation in Voice settings."},
          {"none chosen, and none has a key", nil, [], :unpinned, "not_configured",
           "Dictation has no provider yet. Choose one under Dictation in Voice settings."},
          {"none chosen, and SpaceXAI has a key", nil, [xai_api_key: "k"], :unpinned,
           "not_configured",
           "Dictation has no provider yet. " <>
             "Choose SpaceXAI, which has a key, under Dictation in Voice settings."}
        ] do
      test title do
        choose(unquote(chosen), unquote(keys))
        dictation = start(stream: machine(unquote(machine)))
        # Nothing is said to have started, and nothing was dialled.
        assert_receive {:companion_dictation, ^dictation, event}, @arrival_ms

        assert event == %{
                 "t" => "dictation_ended",
                 "dictation_id" => "d1",
                 "reason" => unquote(reason),
                 "message" => unquote(message),
                 "action" => "voice_settings"
               }

        assert_gone(dictation)
        refute_received {:vendor_dial, _session, _ref, _url, _headers}
      end
    end

    test "the key SpaceXAI has for the chat is one it can dictate with" do
      Application.put_env(:fermix_core, :providers, xai: [api_key: "k"])
      dictation = start([])
      assert ended(dictation)["message"] =~ "or choose SpaceXAI there under Dictation"
    end

    # The choice under Dictation is the one that counts, for the provider that
    # writes and for the one a refusal names.
    test "is the one chosen under Dictation, not voice notes'" do
      choose(:openai, openai_api_key: "k", dictation_backend: "deepgram")
      dictation = start([])
      assert ended(dictation)["message"] =~ "Dictation uses Deepgram, and it has no key yet."

      choose(:local, dictation_backend: "deepgram", deepgram_api_key: "k")
      dictation = start(stream: [socket_mod: VendorSocket])
      assert_receive {:companion_dictation, ^dictation, started}, @arrival_ms
      assert %{"t" => "dictation_started", "provider" => "Deepgram"} = started
      assert %{url: "wss://api.deepgram.com/" <> _listen} = VendorSocket.accept()
    end

    test "of several with a key, the first as Voice settings lists them is offered" do
      choose(:local, xai_api_key: "k", openai_api_key: "k", deepgram_api_key: "k")
      dictation = start(stream: machine(:unpinned))
      assert ended(dictation)["message"] =~ "Choose Deepgram, which has a key, under Dictation"
    end
  end

  describe "a provider that ends it" do
    test "a key refused as the connection is made" do
      dictation = started()
      VendorSocket.refuse(%WebSockex.RequestError{code: 401, message: "Unauthorized"})
      event = assert_over(dictation, "provider_refused")
      assert event["message"] == "OpenAI did not accept the API key. Check it in Voice settings."
      assert event["action"] == "voice_settings"
    end

    test "a key refused inside the connection" do
      {dictation, line} = running()
      VendorSocket.says(line, %{type: "error", error: %{code: "invalid_api_key", message: "no"}})
      assert_over(dictation, "provider_refused")
    end

    test "no connection" do
      dictation = started()
      VendorSocket.refuse(%WebSockex.ConnError{original: :nxdomain})

      assert assert_over(dictation, "provider_unreachable")["message"] ==
               "Fermix could not reach OpenAI. Check the internet connection and try again."
    end

    test "a proxy the stream cannot go through, which trying again does not help" do
      dictation = started()
      VendorSocket.refuse(:proxy_unsupported_transport)

      assert assert_over(dictation, "provider_unreachable")["message"] ==
               "Dictation cannot go through the network proxy, so Fermix did not reach OpenAI."
    end

    test "a connection cut while speaking, with what was heard standing" do
      {dictation, line} = running()
      says(line, "delta", "Tell Anna")
      assert_text(dictation, "Tell Anna")
      VendorSocket.hangs_up(line, %{reason: {:remote, :closed}})

      assert assert_over(dictation, "provider_unreachable")["message"] ==
               "Fermix lost the connection to OpenAI. The last words may be missing."
    end

    test "an error of its own, whose words are not repeated" do
      {dictation, line} = running()

      VendorSocket.says(line, %{type: "error", error: %{code: "server_error", message: "vendor"}})

      assert assert_over(dictation, "failed")["message"] ==
               "Dictation stopped because OpenAI ended it. Try again."
    end

    test "no credit, and no access to the model, each with what to do about it" do
      for {code, message} <- [
            {"insufficient_quota",
             "OpenAI says this account is out of credit or at its spending limit. " <>
               "Check it with OpenAI, or choose another provider under Dictation in Voice settings."},
            {"model_not_found",
             "This OpenAI key cannot use the model dictation needs. " <>
               "Check it with OpenAI, or choose another provider under Dictation in Voice settings."}
          ] do
        {dictation, line} = running()
        VendorSocket.says(line, %{type: "error", error: %{code: code, message: "vendor"}})
        event = assert_over(dictation, "provider_refused")
        assert event["message"] == message
        assert event["action"] == "voice_settings"
      end
    end

    test "a transcript SpaceXAI ends before it was asked to" do
      dictation = started(stream: [backend: XAI, api_key: "k", socket_mod: VendorSocket])
      line = VendorSocket.accept()
      VendorSocket.says(line, %{type: "transcript.created"})
      VendorSocket.says(line, %{type: "transcript.done", text: ""})

      assert assert_over(dictation, "failed")["message"] ==
               "Dictation stopped because SpaceXAI ended it. Try again."
    end

    test "a stream that crashed" do
      {dictation, line} = running()
      Process.exit(line.session, :kill)
      assert_over(dictation, "failed")
    end

    test "a stream that crashed while it was being opened" do
      dictation = started()
      {session, _ref, _url, _headers} = VendorSocket.dialled()
      Process.exit(session, :kill)
      assert_over(dictation, "failed")
    end
  end

  describe "the bounds" do
    test "sound past the limit is not sent, and the last words of what fits are" do
      {dictation, line} = running(max_audio_bytes: 2 * @second_bytes - 2)
      :ok = Dictation.audio(dictation, @second)
      :ok = Dictation.audio(dictation, @second)
      # Sound after the end of it, and the client's own finish, change nothing.
      :ok = Dictation.audio(dictation, @second)
      :ok = Dictation.finish(dictation)

      assert audio_until_commit(line) in 95_994..96_000
      says(line, "completed", "All of it.")
      assert_text(dictation, "All of it.")

      assert assert_over(dictation, "limit")["message"] ==
               "Dictation stops after 10 minutes. What you said is in the message."
    end

    test "sound that is exactly the limit is no more than it" do
      {dictation, line} = running(max_audio_bytes: @second_bytes)
      :ok = Dictation.audio(dictation, @second)
      :ok = Dictation.finish(dictation)
      assert audio_until_commit(line) == 48_000
      says(line, "completed", "All of it.")
      assert_text(dictation, "All of it.")
      assert_over(dictation, "done")
    end

    test "ten minutes of sound is the limit, and 15 seconds of silence" do
      dictation = started()
      assert %{max_audio_bytes: 19_200_000, silence_ms: 15_000} = :sys.get_state(dictation)
      :ok = Dictation.cancel(dictation)
      assert_gone(dictation)
      answered()
    end

    test "a text past what one event holds is not sent, and the last that fitted stands" do
      {dictation, line} = running()
      fits = String.duplicate("a", Protocol.max_dictation_text_bytes())
      says(line, "delta", fits)
      assert_text(dictation, fits)
      says(line, "delta", "a")

      assert assert_over(dictation, "limit")["message"] ==
               "Dictation stopped because the message is as long as it can be."
    end

    test "sound held for a provider that does not answer: 30 seconds, and no more" do
      dictation = started()
      {unanswered, _ref, _url, _headers} = VendorSocket.dialled()
      for _second <- 1..30, do: Dictation.audio(dictation, @second)
      assert %{untaken_bytes: 960_000} = :sys.get_state(dictation)

      :ok = Dictation.audio(dictation, @second)
      assert assert_over(dictation, "provider_unreachable")["message"] =~ "could not reach OpenAI"
      # It was the sound that ended it: the provider is still being dialled.
      assert Process.alive?(unanswered)
    end

    test "sound handed to a stream that is stuck: 30 seconds, and no more" do
      {dictation, line} = running()
      :ok = :sys.suspend(line.session)
      for _second <- 1..30, do: Dictation.audio(dictation, @second)
      assert %{untaken_bytes: 960_000} = :sys.get_state(dictation)

      :ok = Dictation.audio(dictation, @second)
      assert assert_over(dictation, "provider_unreachable")["message"] =~ "lost the connection"
      :ok = :sys.resume(line.session)
    end

    test "sound the stream has taken no longer counts" do
      {dictation, line} = running()

      for _second <- 1..40 do
        :ok = Dictation.audio(dictation, @second)
        settle(line, dictation)
      end

      assert %{untaken_bytes: 0, audio_bytes: 1_280_000} = :sys.get_state(dictation)
    end

    test "a provider that stops taking sound ends it" do
      {dictation, _line} = running(stream: stream(VendorSocket.Wedged))
      for _second <- 1..30, do: Dictation.audio(dictation, @second)
      assert_over(dictation, "provider_unreachable")
    end

    test "no sound for too long ends it" do
      dictation = started(silence_ms: 1)

      assert assert_over(dictation, "interrupted")["message"] ==
               "Dictation stopped because no sound was reaching Fermix."

      answered()
    end

    test "each sound starts the silence again, and none counts after the last" do
      {dictation, _line} = running()
      %{silence: {first, _timer}} = :sys.get_state(dictation)
      :ok = Dictation.audio(dictation, @second)
      %{silence: {second, _timer}} = :sys.get_state(dictation)
      assert first != second
      send(dictation, {:silence, first})
      assert %{closing: nil} = :sys.get_state(dictation)

      :ok = Dictation.finish(dictation)
      assert %{silence: nil} = :sys.get_state(dictation)
      send(dictation, {:silence, second})
      assert %{closing: :done} = :sys.get_state(dictation)
    end
  end

  describe "stopping" do
    test "a cancel ends the dictation and its stream, and nothing is said" do
      {dictation, line} = running()
      stream = Process.monitor(line.session)
      :ok = Dictation.cancel(dictation)
      assert_gone(dictation)
      assert_receive {:DOWN, ^stream, :process, _session, _reason}, @arrival_ms
      refute_received {:companion_dictation, _dictation, _event}
    end

    test "a stream opened for a dictation that is gone ends by itself" do
      dictation = started()
      :ok = Dictation.cancel(dictation)
      assert_gone(dictation)
      line = VendorSocket.accept()
      stream = Process.monitor(line.session)
      assert_receive {:DOWN, ^stream, :process, _session, _reason}, @arrival_ms
    end

    test "a connection that is gone takes the dictation and its stream with it" do
      test = self()

      connection =
        spawn(fn ->
          {:ok, dictation} = Dictation.start("d1", stream: stream())
          send(test, {:started, dictation})
          receive do: (:leave -> :ok)
        end)

      assert_receive {:started, dictation}, @arrival_ms
      line = VendorSocket.accept()
      monitors = for pid <- [dictation, line.session], do: Process.monitor(pid)
      send(connection, :leave)
      for ref <- monitors, do: assert_receive({:DOWN, ^ref, :process, _pid, _reason}, @arrival_ms)
    end
  end

  describe "what nobody else reads" do
    test "a dictation that crashed reports neither the sound nor the words" do
      log =
        capture_log(fn ->
          {dictation, line} = running()
          says(line, "delta", "the private words")
          assert_text(dictation, "the private words")
          GenServer.cast(dictation, {:audio, "not-the-private-sound"})
          assert_gone(dictation)
        end)

      assert log =~ "Dictation"
      refute log =~ "private words"
      refute log =~ "private-sound"
      refute log =~ "sk-test"
    end

    # The frame of a function that has no clause carries what it was called with.
    test "nor when the crash names the function it was called with" do
      log =
        capture_log(fn ->
          {dictation, line} = running()
          says(line, "delta", "the private words")
          assert_text(dictation, "the private words")
          GenServer.cast(dictation, :nothing_it_knows)
          assert_gone(dictation)
        end)

      assert log =~ "handle_cast(:nothing_it_knows"
      refute log =~ "private words"
      refute log =~ "sk-test"
    end

    test "a message it does not know changes nothing" do
      {dictation, line} = running()
      send(dictation, :nothing_it_knows)
      says(line, "delta", "still here")
      assert_text(dictation, "still here")
    end

    # What the trace knows a live dictation by, and withholds its content for.
    test "its provider call is the dictation agent's, in a session of its own" do
      {dictation, line} = running()
      id = :sys.get_state(line.session).opts[:session_id]
      assert id =~ ~r/\Alive_dictation_[0-9a-f]{32}\z/
      TelemetryCapture.attach([[:fermix, :provider, :call]], session_id: id)

      :ok = Dictation.audio(dictation, @second)
      :ok = Dictation.finish(dictation)
      _sent = audio_until_commit(line)
      says(line, "completed", "the private words")
      assert_text(dictation, "the private words")
      assert_over(dictation, "done")

      assert_receive {:telemetry, _event, _measured, %{agent: "live_dictation"} = call},
                     @arrival_ms

      refute inspect(call) =~ "private words"
    end

    test "the end is logged by its reason and the provider's name alone" do
      log =
        with_log_level(:debug, fn ->
          {dictation, line} = running()
          says(line, "delta", "the private words")
          assert_text(dictation, "the private words")

          VendorSocket.hangs_up(line, %{reason: {:remote, 1011, "the vendor's words"}})
          assert_over(dictation, "provider_unreachable")
        end)

      assert log =~ "live dictation over: provider_unreachable (reconnect_exhausted), "
      assert log =~ "provider: OpenAI"
      refute log =~ "private words"
      refute log =~ "vendor's words"
    end

    test "with the provider's code when it gave one, which is all that says what is wrong" do
      for {code, end_line} <- [
            {"insufficient_quota", "provider_refused (no_credit: insufficient_quota)"},
            {"server_error", "failed (vendor_error: server_error)"},
            {"the vendor's words", "failed (vendor_error: error)"}
          ] do
        log =
          with_log_level(:debug, fn ->
            {dictation, line} = running()
            VendorSocket.says(line, %{type: "error", error: %{code: code, message: "a secret"}})
            assert ended(dictation)
          end)

        assert log =~ "live dictation over: " <> end_line
        refute log =~ "vendor's words"
        refute log =~ "a secret"
      end
    end

    test "and never SpaceXAI's message, which has no code beside it" do
      log =
        with_log_level(:debug, fn ->
          dictation = started(stream: [backend: XAI, api_key: "k", socket_mod: VendorSocket])
          VendorSocket.says(VendorSocket.accept(), %{type: "error", message: "secretword"})
          assert_over(dictation, "failed")
        end)

      assert log =~ "live dictation over: failed (protocol_error), provider: SpaceXAI"
      refute log =~ "secretword"
    end
  end

  describe "the sentences" do
    @whys [
      :done,
      {:no_provider, nil},
      {:no_provider, "SpaceXAI"},
      {:not_configured, "OpenAI", nil},
      {:not_configured, "OpenAI", "SpaceXAI"},
      :not_installed,
      {:no_build, nil},
      {:no_build, "SpaceXAI"},
      {:not_live, nil},
      {:not_live, "SpaceXAI"},
      {:refused, "OpenAI"},
      {:no_credit, "OpenAI"},
      {:no_access, "OpenAI"},
      {:unreachable, "OpenAI"},
      {:proxied, "OpenAI"},
      {:lost, "OpenAI"},
      {:failed, "OpenAI"},
      {:limit, :sound},
      {:limit, :text},
      :busy,
      :silent,
      :crashed,
      {:device_role, "This engine runs in the device role; the primary is elsewhere."}
    ]

    test "each end is one the wire takes, and every reason has one" do
      reasons =
        for why <- @whys do
          {type, payload} = Map.pop!(DictationEnd.event("d1", why), "t")
          assert {:ok, _line} = Protocol.encode_server_event(type, payload)
          refute to_string(payload["message"]) =~ ~r/[!—]/
          payload["reason"]
        end

      assert Enum.uniq(Enum.sort(reasons)) == Enum.sort(Protocol.dictation_reasons())
    end

    test "are the ones the protocol's fixtures show" do
      said = for why <- @whys, do: Map.drop(DictationEnd.event("d1", why), ["t", "dictation_id"])

      shown =
        for line <- File.stream!(fixtures()),
            %{"type" => "dictation_ended"} = event <- [Jason.decode!(line)],
            do: Map.drop(event, ["type", "dictation_id"])

      assert length(shown) == length(Protocol.dictation_reasons())
      assert shown -- said == []
    end
  end

  defp fixtures,
    do: Application.app_dir(:fermix_core, "priv/companion/fixtures/server_events.jsonl")

  defp choose(backend, keys \\ [])

  defp choose(nil, keys), do: Application.put_env(:fermix_core, :transcription, keys)

  defp choose(backend, keys) do
    config = [backend: Atom.to_string(backend)] ++ keys
    Application.put_env(:fermix_core, :transcription, config)
  end

  defp machine(:pinned), do: [releases: FermixTestSupport.SttPins.for_this_host()]
  defp machine(:unpinned), do: [releases: %{}]

  defp stream(socket_mod \\ VendorSocket),
    do: [backend: OpenAI, api_key: "sk-test", socket_mod: socket_mod]

  defp start(opts \\ [stream: stream()]) do
    {:ok, dictation} = Dictation.start("d1", opts)
    dictation
  end

  # Under way, its provider dialled and not answered yet.
  defp started(opts \\ []) do
    dictation = start(Keyword.put_new(opts, :stream, stream()))
    assert_receive {:companion_dictation, ^dictation, %{"t" => "dictation_started"}}, @arrival_ms
    dictation
  end

  # What `fun` logs at `level` and above, which the suite's own level hides.
  defp with_log_level(level, fun) do
    standing = Logger.level()
    on_exit(fn -> Logger.configure(level: standing) end)
    Logger.configure(level: level)
    capture_log(fun)
  end

  # Takes the dial of a dictation that is over, or the next test would get it.
  defp answered, do: VendorSocket.refuse(%WebSockex.ConnError{original: :nxdomain})

  # Under way, its provider connected and told what it is for.
  defp running(opts \\ []) do
    dictation = started(opts)
    line = VendorSocket.accept()
    assert {:text, _session_update} = VendorSocket.next_heard(line)
    {dictation, line}
  end

  defp says(line, "delta", words),
    do: VendorSocket.says(line, %{type: @event <> "delta", item_id: "i", delta: words})

  defp says(line, "completed", words),
    do: VendorSocket.says(line, %{type: @event <> "completed", item_id: "i", transcript: words})

  # A second of sound and a stop, with the vendor told that was all.
  defp stopped(dictation, line, told) do
    :ok = Dictation.audio(dictation, @second)
    :ok = Dictation.finish(dictation)
    assert {:audio, sound} = VendorSocket.next_heard(line)
    assert byte_size(sound) == @second_bytes
    assert {:text, last} = VendorSocket.next_heard(line)
    assert Jason.decode!(last) == %{"type" => told}
  end

  # Everything sent so far has been handled, by the stream and then here.
  defp settle(line, dictation) do
    _session = :sys.get_state(line.session)
    _dictation = :sys.get_state(dictation)
    :ok
  end

  # The sound the vendor was sent, in its own 24 kHz bytes, up to the commit.
  defp audio_until_commit(line, bytes \\ 0) do
    case VendorSocket.next_heard(line) do
      {:audio_text, payload} ->
        audio = Base.decode64!(Jason.decode!(payload)["audio"])
        audio_until_commit(line, bytes + byte_size(audio))

      {:text, payload} ->
        case Jason.decode!(payload)["type"] do
          "session.update" -> audio_until_commit(line, bytes)
          "input_audio_buffer.commit" -> bytes
        end
    end
  end

  defp assert_event(dictation, event) do
    assert_receive {:companion_dictation, ^dictation, received}, @arrival_ms
    assert received == event
    :ok = Dictation.written(dictation)
  end

  defp assert_text(dictation, text),
    do:
      assert_event(dictation, %{"t" => "dictation_text", "dictation_id" => "d1", "text" => text})

  defp ended(dictation) do
    assert_receive {:companion_dictation, ^dictation, %{"t" => "dictation_ended"} = event},
                   @arrival_ms

    event
  end

  # The next event is the end, for `reason`, and nothing follows it.
  defp assert_over(dictation, reason) do
    assert_receive {:companion_dictation, ^dictation, event}, @arrival_ms
    assert %{"t" => "dictation_ended", "dictation_id" => "d1", "reason" => ^reason} = event
    assert_gone(dictation)
    refute_received {:companion_dictation, ^dictation, _more}
    event
  end

  defp assert_gone(dictation) do
    ref = Process.monitor(dictation)
    assert_receive {:DOWN, ^ref, :process, ^dictation, _reason}, @arrival_ms
  end

  defp restore(key, nil), do: Application.delete_env(:fermix_core, key)
  defp restore(key, value), do: Application.put_env(:fermix_core, key, value)
end
