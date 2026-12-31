defmodule FermixCore.Transcription.LiveStreamTest do
  # async: false: the scripted vendor socket reports to one registered name, and
  # the backend choice and its keys are app env.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Home.Dictation
  alias FermixCore.Transcription
  alias FermixCore.Transcription.Deepgram
  alias FermixCore.Transcription.DeepgramStream
  alias FermixCore.Transcription.LiveText
  alias FermixCore.Transcription.Local
  alias FermixCore.Transcription.OpenAI
  alias FermixCore.Transcription.Registry
  alias FermixCore.Transcription.Segment
  alias FermixCore.Transcription.StreamSession
  alias FermixCore.Transcription.XAI
  alias FermixCore.Transcription.XAIStream
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.VendorSocket

  @moduletag :capture_log

  @arrival_ms 10_000

  setup do
    kept = for key <- [:transcription, :providers, :telemetry], do: {key, env(key)}
    Application.put_env(:fermix_core, :transcription, [])
    Application.put_env(:fermix_core, :providers, [])
    Application.put_env(:fermix_core, :telemetry, capture_content: false)
    on_exit(fn -> Enum.each(kept, &restore/1) end)
    VendorSocket.observe!()
    :ok
  end

  defp env(key), do: Application.get_env(:fermix_core, key)
  defp restore({key, nil}), do: Application.delete_env(:fermix_core, key)
  defp restore({key, value}), do: Application.put_env(:fermix_core, key, value)

  defp choose(config), do: Application.put_env(:fermix_core, :transcription, config)

  defp open(backend, opts \\ []) do
    test = self()
    opts = Keyword.merge([backend: backend, api_key: "a-key", socket_mod: VendorSocket], opts)
    opening = Task.async(fn -> Transcription.open_live(test, opts) end)
    line = VendorSocket.accept()
    assert {:ok, session} = Task.await(opening, @arrival_ms)
    assert session == line.session
    line
  end

  defp open_xai(opts \\ []) do
    line = open(XAI, opts)
    VendorSocket.says(line, %{type: "transcript.created"})
    line
  end

  # What stands once every segment the session has sent so far is composed.
  defp heard(line) do
    _settled = :sys.get_state(line.session)

    line.session
    |> arrived()
    |> Enum.reduce(LiveText.new(), &LiveText.put(&2, &1))
    |> LiveText.text()
  end

  defp arrived(session) do
    receive do
      {:transcript_segment, ^session, %Segment{} = segment} -> [segment | arrived(session)]
    after
      0 -> []
    end
  end

  defp capture do
    Path.join(__DIR__, "fixtures/xai_stream/capture_live.jsonl")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  defp partial(text, start, final?, speech_final?) do
    %{
      type: "transcript.partial",
      text: text,
      start: start,
      duration: 1.0,
      is_final: final?,
      speech_final: speech_final?
    }
  end

  defp results(text, start, final?) do
    %{
      type: "Results",
      start: start,
      duration: 1.0,
      is_final: final?,
      channel: %{alternatives: [%{transcript: text}]}
    }
  end

  describe "which backend can go live" do
    test "every shipped backend says it can, the on-device one included" do
      live = for {name, module} <- Registry.backends(), module.capabilities().live?, do: name
      assert live == [:deepgram, :local, :openai, :xai]

      for {_name, module} <- Registry.backends(), module.capabilities().live? do
        Code.ensure_loaded!(module)
        assert function_exported?(module, :open_live, 2)
      end
    end

    test "OpenAI and the on-device one say a stream of theirs can wait, and can say with what" do
      waits = for {name, module} <- Registry.backends(), module.capabilities()[:waits?], do: name
      assert waits == [:local, :openai]

      choose(openai_api_key: "a-key", deepgram_api_key: "a-key", xai_api_key: "a-key")
      assert {:ok, {OpenAI, _digest}} = Transcription.live_settings(OpenAI, [])
      for module <- [Deepgram, XAI], do: assert(Transcription.live_settings(module, []) == :none)
      assert Transcription.live_settings(Local, releases: %{}) == :none

      choose([])
      assert Transcription.live_settings(OpenAI, []) == :none
    end

    test "the chosen one is named once it is set up" do
      choose(backend: "deepgram", deepgram_api_key: "a-key")
      assert Transcription.live_backend() == {:ok, {:deepgram, Deepgram}}
    end

    test "one with no key is named as not set up, and nothing is dialled" do
      choose(backend: "openai")
      assert Transcription.live_backend() == {:error, {:not_configured, :openai}}
      assert Transcription.open_live(self()) == {:error, {:not_configured, :openai}}
      refute_received {:vendor_dial, _session, _ref, _url, _headers}
    end

    test "the on-device one is named as still to be installed, or as having no build here" do
      choose(backend: "local")
      pinned = [releases: FermixTestSupport.SttPins.for_this_host()]

      assert Transcription.live_backend(pinned) == {:error, {:not_installed, :local}}
      assert Transcription.live_backend(releases: %{}) == {:error, {:no_build, :local}}

      assert Transcription.open_live(self(), [backend: Local] ++ pinned) ==
               {:error, {:not_installed, :local}}
    end

    test "dictation's own choice wins over voice notes', and blank is voice notes'" do
      keys = [openai_api_key: "a-key", deepgram_api_key: "a-key"]
      choose([backend: "openai", dictation_backend: "deepgram"] ++ keys)
      assert Transcription.live_backend() == {:ok, {:deepgram, Deepgram}}
      assert {:ok, {:openai, _module}} = Transcription.active_backend()

      choose([backend: "local", dictation_backend: "deepgram"] ++ keys)
      assert Transcription.live_backend() == {:ok, {:deepgram, Deepgram}}

      for blank <- ["", nil] do
        choose([backend: "openai", dictation_backend: blank] ++ keys)
        assert {:ok, {:openai, _module}} = Transcription.live_backend()
      end
    end

    # The key `model` is voice notes' and an OpenAI model is refused by Deepgram.
    test "a provider of dictation's own never gets the model of voice notes' provider" do
      choose(
        backend: "openai",
        model: "gpt-4o-mini-transcribe",
        dictation_backend: "deepgram",
        deepgram_api_key: "a-key"
      )

      assert open(nil, api_key: nil).url =~ "model=nova-3"

      choose(backend: "deepgram", model: "nova-2", deepgram_api_key: "a-key")
      assert open(nil, api_key: nil).url =~ "model=nova-2"
    end

    test "a backend nobody chose, or that Fermix does not know, is no backend" do
      for config <- [[], [backend: "whisper-cpp"], [dictation_backend: "whisper-cpp"]] do
        choose(config)
        assert Transcription.live_backend() == {:error, :no_backend}
      end
    end

    # What may be offered in place of a choice that cannot dictate.
    test "the ones with a key are listed, whatever is chosen, and never the on-device one" do
      choose(backend: "openai")
      assert Transcription.live_ready_backends() == []

      choose(backend: "local", xai_api_key: "a-key", deepgram_api_key: "a-key")
      assert Transcription.live_ready_backends() == [{:deepgram, Deepgram}, {:xai, XAI}]
    end

    test "OpenAI goes live on its live model whatever model voice notes use" do
      choose(backend: "openai", model: "whisper-1", openai_api_key: "a-key")
      line = open(nil, api_key: nil)
      assert {:text, setup} = VendorSocket.next_heard(line)
      assert setup =~ ~s("model":"gpt-live-transcribe")
      refute setup =~ "whisper-1"
    end

    test "every shipped backend has the name a person reads" do
      assert Enum.map(Registry.backends(), fn {name, _module} -> Registry.label(name) end) ==
               ["Deepgram", "On your computer", "OpenAI", "SpaceXAI"]
    end
  end

  # Code on Linux and on a phone dictates by a finished clip.
  describe "a recorded dictation" do
    test "is written by dictation's provider, on that provider's own model" do
      choose(
        backend: "openai",
        model: "gpt-4o-mini-transcribe",
        openai_api_key: "a-key",
        dictation_backend: "deepgram",
        deepgram_api_key: "a-key"
      )

      assert %{available: true, backend: :deepgram} = Dictation.capability([])
      assert {"/v1/listen", query} = clip_request()
      assert query =~ "model=nova-3"
    end

    test "follows voice notes, model and all, while dictation has no provider of its own" do
      choose(backend: "deepgram", model: "nova-2", deepgram_api_key: "a-key")
      assert %{available: true, backend: :deepgram} = Dictation.capability([])
      assert {"/v1/listen", query} = clip_request()
      assert query =~ "model=nova-2"
    end

    # An app shows the hello's provider for as long as Code stays open.
    test "names the provider that takes it as it begins, changed since the hello or not" do
      choose_openai()
      assert %{backend: :openai, processing: "provider"} = Dictation.capability([])
      s = recorder()
      assert {:ok, %{backend: :openai, processing: "provider"}} = begin_clip(s)

      choose_deepgram()
      other = %{s | actor: "tablet"}
      assert {:ok, %{backend: :deepgram, processing: "provider"}} = begin_clip(other)
    end

    test "ends when the provider changes before it is whole, and no provider hears it" do
      choose_openai()
      s = recorder()
      assert {:ok, begun} = begin_clip(s)
      assert {:ok, _} = upload(s, "chunk", begun)
      choose_deepgram()
      assert upload(s, "finish", begun) == {:error, :upload_closed}
      refute_received {:asked, _path}

      # A choice that can take no recording is said as that.
      other = %{s | actor: "tablet"}
      assert {:ok, begun} = begin_clip(other)
      assert {:ok, _} = upload(other, "chunk", begun)
      choose([])
      assert upload(other, "finish", begun) == {:error, :transcription_unavailable}
      refute_received {:asked, _path}
    end

    # The access check comes after the provider's, right before the clip goes.
    test "is heard by the provider it was begun for when the choice changes as it goes" do
      choose_openai()
      whole = :counters.new(1, [])

      s =
        recorder(fn ->
          if :counters.get(whole, 1) == 1, do: choose_deepgram()
          true
        end)

      assert {:ok, begun} = begin_clip(s)
      assert {:ok, _} = upload(s, "chunk", begun)
      :counters.put(whole, 1, 1)
      assert {:ok, %{text: "words"}} = upload(s, "finish", begun)
      assert_received {:asked, "/v1/audio/transcriptions"}
      refute_received {:asked, _path}
    end

    defp choose_openai, do: choose([backend: "openai"] ++ both_keys())

    defp choose_deepgram,
      do: choose([backend: "openai", dictation_backend: "deepgram"] ++ both_keys())

    defp both_keys, do: [openai_api_key: "a-key", deepgram_api_key: "a-key"]

    # A device's scope as the home holds it, whose provider is this test.
    defp recorder(authorized? \\ fn -> true end) do
      dir = FermixTestSupport.SafeRm.make_tmp_dir!("begun-dictation")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)
      active = :"begun_dictation_active_#{System.unique_integer([:positive])}"
      clients = :"begun_dictation_clients_#{System.unique_integer([:positive])}"
      start_supervised!({Elixir.Registry, keys: :unique, name: active}, id: :active)
      start_supervised!({Elixir.Registry, keys: :duplicate, name: clients}, id: :clients)

      %{
        home: "home",
        owner: "main",
        actor: "phone",
        device: "phone",
        executor_id: "studio_02",
        binding_revision: 1,
        window: "window",
        authorized?: authorized?,
        opts: [
          active: active,
          registry: clients,
          sessions: start_supervised!({DynamicSupervisor, strategy: :one_for_one}),
          task_supervisor: start_supervised!(Task.Supervisor),
          home: dir,
          transcription: [req_options: [plug: provider(self())]]
        ]
      }
    end

    defp provider(test) do
      fn conn ->
        send(test, {:asked, conn.request_path})
        Req.Test.json(conn, %{"text" => "words"})
      end
    end

    defp begin_clip(s) do
      Dictation.call(s, %{
        "type" => "coding_dictation_begin",
        "draft_id" => "draft_01",
        "draft_revision" => 1,
        "mime" => "audio/wav",
        "size" => byte_size(wav()),
        "sha256" => Base.encode16(:crypto.hash(:sha256, wav()), case: :lower)
      })
    end

    defp upload(s, step, begun) do
      Dictation.call(s, %{
        "type" => "coding_dictation_" <> step,
        "upload_id" => begun.upload_id,
        "offset" => 0,
        "data" => Base.encode64(wav())
      })
    end

    defp wav do
      <<"RIFF", 8036::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
        16_000::little-32, 32_000::little-32, 2::little-16, 16::little-16, "data",
        8000::little-32, 0::size(8000)-unit(8)>>
    end

    defp clip_request do
      dir = FermixTestSupport.SafeRm.make_tmp_dir!("recorded-dictation")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)
      path = Path.join(dir, "clip.ogg")
      File.write!(path, "OGGDATA")
      stub = :"recorded_dictation_#{System.unique_integer([:positive])}"
      test = self()

      Req.Test.stub(stub, fn conn ->
        send(test, {:asked, {conn.request_path, conn.query_string}})
        heard = %{"channels" => [%{"alternatives" => [%{"transcript" => "words"}]}]}
        Req.Test.json(conn, %{"results" => heard})
      end)

      opts = [req_options: [plug: {Req.Test, stub}]]
      assert {:ok, "words"} = Transcription.transcribe_dictation(path, opts)
      assert_received {:asked, request}
      request
    end
  end

  describe "a stream that is not live" do
    test "asks for no interim results, and a meeting on OpenAI is not a live session" do
      assert XAIStream.url() =~ "interim_results=false"
      assert DeepgramStream.url("nova-3") =~ "interim_results=false"
      refute OpenAI.capabilities().streaming?
    end
  end

  describe "SpaceXAI live" do
    test "asks for interim results, on the reconnect too" do
      line = open_xai()
      assert line.url =~ "wss://api.x.ai/v1/stt?"
      assert line.url =~ "interim_results=true"
      VendorSocket.hangs_up(line, :closed)
      assert VendorSocket.accept().url == line.url
    end

    test "words are revised, locked in chunks, and settled by the utterance that repeats them" do
      line = open_xai()
      VendorSocket.says(line, partial("The bal", 0.0, false, false))
      VendorSocket.says(line, partial("The balance is", 0.0, true, false))
      VendorSocket.says(line, partial("ten", 3.0, false, false))
      VendorSocket.says(line, partial("ten dollars", 3.0, true, false))
      VendorSocket.says(line, partial("The balance is ten dollars.", 0.0, true, true))
      VendorSocket.says(line, partial("Thank", 5.0, false, false))
      assert heard(line) == "The balance is ten dollars. Thank"
    end

    test "each step is what a person would read at that moment" do
      line = open_xai()

      steps = [
        {partial("The bal", 0.0, false, false), "The bal"},
        {partial("The balance is", 0.0, true, false), "The balance is"},
        {partial("ten", 3.0, false, false), "The balance is ten"},
        {partial("The balance is ten.", 0.0, true, true), "The balance is ten."},
        {partial("", 4.0, false, false), "The balance is ten."},
        {partial("Than", 5.0, false, false), "The balance is ten. Than"},
        {partial("", 5.0, true, true), "The balance is ten."}
      ]

      Enum.reduce(steps, LiveText.new(), fn {event, expected}, text ->
        VendorSocket.says(line, event)
        _settled = :sys.get_state(line.session)
        text = Enum.reduce(arrived(line.session), text, &LiveText.put(&2, &1))
        assert LiveText.text(text) == expected
        text
      end)
    end

    # A real stream. xAI locks the first words of what it has guessed so far,
    # and guesses the rest again only a second later.
    test "no word a person can read goes away as the words before it are locked" do
      line = open_xai()

      {shown, _text} =
        Enum.map_reduce(capture(), LiveText.new(), fn event, text ->
          VendorSocket.says(line, event)
          if event["type"] != "transcript.done", do: :sys.get_state(line.session)
          text = Enum.reduce(arrived(line.session), text, &LiveText.put(&2, &1))
          {text, text}
        end)

      shown = Enum.map(shown, &LiveText.text/1)
      lengths = Enum.map(shown, &length(String.split(&1)))
      assert lengths == Enum.sort(lengths)

      # The guess opened with the full stop of the sentence before it.
      assert "Thursday When the server starts, it reads the settings." in shown

      assert List.last(shown) ==
               "Thursday When the server starts it reads the settings file and opens every " <>
                 "channel that was turned on before it stopped and then it tells the window " <>
                 "which of them are ready so that nobody has to wait for a message that will " <>
                 "never arrive because the phone was switched off during the night. Remind me " <>
                 "tomorrow at nine to call the dentist and move my meeting with Priya to " <>
                 "Thursday."
    end

    test "words that were not settled when the connection dropped stand" do
      line = open_xai()
      StreamSession.push_pcm(line.session, :binary.copy(<<0, 0>>, 32_000))
      # The socket says it wrote that before it says it is gone, as a real one does.
      _written = :sys.get_state(line.session)
      VendorSocket.says(line, partial("before the cut", 0.0, true, false))
      VendorSocket.hangs_up(line, :closed)
      next = VendorSocket.accept()
      VendorSocket.says(next, partial("after it.", 0.0, true, true))
      assert heard(line) == "before the cut after it."
    end

    test "the finish asks for the end of the transcript and closes on it" do
      line = open_xai()
      VendorSocket.says(line, partial("so far", 0.0, false, false))
      StreamSession.finish(line.session)
      assert VendorSocket.next_heard(line) == {:text, ~s({"type":"audio.done"})}
      VendorSocket.says(line, %{type: "transcript.done", text: "so far", duration: 1.0})
      session = line.session
      assert_receive {:transcript_stream_closed, ^session, _summary}, @arrival_ms
    end

    test "a key it does not accept is refused with 400 or 401" do
      for code <- [400, 401] do
        opening =
          Task.async(fn ->
            Transcription.open_live(self(), backend: XAI, api_key: "k", socket_mod: VendorSocket)
          end)

        VendorSocket.refuse(%WebSockex.RequestError{code: code, message: "no"})
        assert {:error, reason} = Task.await(opening, @arrival_ms)
        assert StreamSession.failure(reason) == :refused
      end
    end
  end

  describe "Deepgram live" do
    test "asks for interim results with the model voice notes use, on the reconnect too" do
      choose(backend: "deepgram", model: "nova-2", deepgram_api_key: "a-key")
      line = open(nil, api_key: nil)
      assert line.url =~ "wss://api.deepgram.com/v1/listen?model=nova-2&"
      assert line.url =~ "interim_results=true"
      VendorSocket.hangs_up(line, :closed)
      assert VendorSocket.accept().url == line.url
    end

    test "a guess is revised and then settled, and the next words follow it" do
      line = open(Deepgram)
      VendorSocket.says(line, results("another", 0.0, false))
      VendorSocket.says(line, results("another big", 0.0, false))
      VendorSocket.says(line, results("Another big problem.", 0.0, true))
      VendorSocket.says(line, results("So", 2.9, false))
      assert heard(line) == "Another big problem. So"
    end

    test "a guess that turned out to be nothing is taken back" do
      line = open(Deepgram)
      VendorSocket.says(line, results("Yes.", 0.0, true))
      VendorSocket.says(line, results("uh", 1.0, false))
      VendorSocket.says(line, results("", 1.0, true))
      VendorSocket.says(line, results("", 2.0, true))
      assert heard(line) == "Yes."
    end
  end

  test "a guess at the last words keeps the finish waiting, on either" do
    for {line, guess} <- [
          {open_xai(), partial("Tell Anna", 0.0, false, false)},
          {open(Deepgram), results("Tell Anna", 0.0, false)}
        ] do
      StreamSession.finish(line.session)
      finished = :sys.get_state(line.session).deadlines.drain
      assert Process.read_timer(finished)

      VendorSocket.says(line, guess)
      assert heard(line) == "Tell Anna"
      assert Process.read_timer(finished) == false
      assert Process.read_timer(:sys.get_state(line.session).deadlines.drain)
    end
  end

  describe "audio a live session is pushed" do
    @second_of_audio :binary.copy(<<0, 0>>, 16_000)

    test "is answered for as it is taken, on every backend" do
      for backend <- [OpenAI, XAI, Deepgram] do
        line = open(backend)
        session = line.session
        StreamSession.push_pcm(session, @second_of_audio)
        assert_receive {:transcript_audio_taken, ^session, 32_000}, @arrival_ms
      end
    end

    test "is never dropped: a vendor that takes none of it ends the stream" do
      # SpaceXAI that never says it is ready, and a Deepgram and an OpenAI that
      # take a window's worth and no more.
      for {backend, socket_mod} <- [
            {XAI, VendorSocket},
            {Deepgram, VendorSocket.Wedged},
            {OpenAI, VendorSocket.Wedged}
          ] do
        line = open(backend, socket_mod: socket_mod)
        session = line.session
        for _second <- 1..40, do: StreamSession.push_pcm(session, @second_of_audio)

        assert_receive {:transcript_stream_error, ^session, {:audio_backlog, 960_000}},
                       @arrival_ms

        assert StreamSession.failure({:audio_backlog, 960_000}) == :lost
      end
    end

    test "a stream that is not live answers for none of it" do
      {:ok, session} = start_not_live()
      StreamSession.push_pcm(session, @second_of_audio)
      _taken = :sys.get_state(session)
      refute_received {:transcript_audio_taken, _session, _bytes}
    end

    defp start_not_live do
      test = self()
      opts = [backend: XAI, api_key: "k", socket_mod: VendorSocket]
      opening = Task.async(fn -> Transcription.open_stream(test, opts) end)
      _line = VendorSocket.accept()
      Task.await(opening, @arrival_ms)
    end
  end

  describe "why a stream failed" do
    test "is one of six kinds a person can act on" do
      refused = %WebSockex.RequestError{code: 401, message: "Unauthorized"}
      forbidden = %WebSockex.RequestError{code: 403, message: "Forbidden"}
      limited = %WebSockex.RequestError{code: 429, message: "Too Many Requests"}

      for {reason, kind} <- [
            {{:refused, "invalid_api_key"}, :refused},
            {{:ws_start_failed, refused}, :refused},
            {{:ws_start_failed, forbidden}, :refused},
            {{:ws_start_failed, limited}, :failed},
            {{:ws_start_failed, %WebSockex.ConnError{original: :nxdomain}}, :unreachable},
            {{:ws_start_failed, :proxied}, :unreachable},
            {{:reconnect_exhausted, :closed}, :lost},
            {{:drain_interrupted, :closed}, :lost},
            {{:timeout, :transcription_ws_close_drain, 10_000}, :lost},
            {{:audio_backlog, 960_000}, :lost},
            {{:no_credit, "insufficient_quota"}, :no_credit},
            {{:no_access, "model_not_found"}, :no_access},
            {{:protocol_error, "server_error"}, :failed}
          ] do
        assert StreamSession.failure(reason) == kind, inspect(reason)
      end
    end
  end

  describe "what is private" do
    test "neither a live session's words nor its vendor's are in a log line or the trace" do
      Application.put_env(:fermix_core, :telemetry, capture_content: true)

      for {backend, words} <- [
            {XAI, partial("SECRET words", 0.0, true, true)},
            {Deepgram, results("SECRET words", 0.0, true)}
          ] do
        id = "live_dictation_#{backend.name()}_private"
        TelemetryCapture.attach([[:fermix, :provider, :call]], session_id: id)

        log =
          capture_log(fn ->
            line = open(backend, session_id: id)
            VendorSocket.says(line, words)
            # A frame of words with no times is one the session cannot read.
            VendorSocket.says(line, Map.delete(words, :start))
            assert heard(line) == "SECRET words"
            assert :ok = StreamSession.stop(line.session)
          end)

        assert log =~ "undecodable: withheld"
        refute log =~ "SECRET"
        assert_receive {:telemetry, _event, _took, %{session_id: ^id} = metadata}, @arrival_ms
        assert metadata.agent == "live_dictation"
        assert metadata.content_withheld
        refute inspect(metadata) =~ "SECRET"
      end
    end

    test "a live session's crash report is private, and any other session's is as it was" do
      for module <- [XAIStream, DeepgramStream] do
        status = %{state: %{live: nil, preview: "words"}, message: :m}
        assert module.format_status(status) == status
      end

      for backend <- [XAI, Deepgram] do
        line = open(backend)

        report =
          inspect(:sys.get_status(line.session), limit: :infinity, printable_limit: :infinity)

        assert report =~ "private"
        refute report =~ "a-key"
      end
    end
  end
end
