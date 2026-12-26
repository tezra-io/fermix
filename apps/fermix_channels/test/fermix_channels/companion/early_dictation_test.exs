defmodule FermixChannels.Companion.EarlyDictationTest do
  @moduledoc """
  A dictation whose provider is connected before it starts, with this test as
  its connection and a scripted vendor behind the real stream session: taken,
  still on its way, lost, out of date, asleep, too old, asked for no more. No
  socket is opened, no key is needed, and no test waits for time: the clock is
  the test's, and a deadline is fired by the message it would send.
  """
  # async: false: the scripted vendor reports to one registered name, and which
  # providers have a key is app env.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixChannels.Companion.Dictation
  alias FermixTestSupport.VendorSocket

  @moduletag :capture_log

  @arrival_ms 10_000
  @event "conversation.item.input_audio_transcription."
  @second Base.encode64(:binary.copy(<<0, 0>>, 16_000))
  @openai "wss://api.openai.com/v1/realtime?intent=transcription"

  defmodule RefusedAtOnce do
    @moduledoc "A vendor whose refusal is there before its connection is handed over."
    alias FermixTestSupport.VendorSocket

    defdelegate send_text(socket, payload), to: VendorSocket
    defdelegate close(socket), to: VendorSocket

    def start(opts) do
      with {:ok, socket} <- VendorSocket.start(opts) do
        refusal = Jason.encode!(%{type: "error", error: %{code: "invalid_api_key"}})
        send(self(), {:transcription_ws, socket, {:frame, {:text, refusal}}})
        {:ok, socket}
      end
    end
  end

  setup do
    VendorSocket.observe!()
    providers = Application.get_env(:fermix_core, :providers)
    transcription = Application.get_env(:fermix_core, :transcription)
    Application.put_env(:fermix_core, :providers, [])
    choose(:openai, openai_api_key: "sk-one")

    on_exit(fn ->
      restore(:providers, providers)
      restore(:transcription, transcription)
    end)

    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, 1_000_000)
    %{clock: clock}
  end

  describe "a connection opened ahead of time" do
    test "is the one the dictation uses, and the rest of it is any dictation", ctx do
      {dictation, line} = ready(ctx)
      assert line.url == @openai
      assert line.headers == [{"Authorization", "Bearer sk-one"}]
      # The sound's silence and its limit are the dictation's, not the wait's.
      assert %{silence: nil, audio_bytes: 0} = :sys.get_state(dictation)
      assert_nothing_said(dictation)

      begin(dictation)
      assert %{silence: {_token, _timer}, keeping: keeping} = :sys.get_state(dictation)
      assert keeping == %{}
      :ok = Dictation.audio(dictation, @second)
      :ok = Dictation.finish(dictation)
      assert audio_until_commit(line) == 48_000
      says(line, "completed", "Tell Anna.")
      assert_text(dictation, "Tell Anna.")
      assert_done(dictation)
    end

    test "is sent nothing before the dictation but what it is for", ctx do
      {dictation, line} = ready(ctx)
      _state = settle(line, dictation)
      refute_received {:vendor_heard, _socket, _what}
    end

    test "that is still being made is waited for, and what was said meanwhile is not lost",
         ctx do
      dictation = prepare(ctx)
      {session, ref, _url, _headers} = VendorSocket.dialled()
      begin(dictation)
      :ok = Dictation.audio(dictation, @second)
      :ok = Dictation.audio(dictation, @second)
      :ok = Dictation.finish(dictation)

      send(session, {ref, :open})
      assert_receive {:vendor_open, ^ref, socket}, @arrival_ms
      line = %{session: session, socket: socket}
      assert audio_until_commit(line) == 96_000
      says(line, "completed", "Tell Anna.")
      assert_text(dictation, "Tell Anna.")
      assert_done(dictation)
      refute_received {:vendor_dial, _session, _ref, _url, _headers}
    end

    test "that is lost after the start ends the dictation, as any would", ctx do
      {dictation, line} = ready(ctx)
      begin(dictation)
      VendorSocket.hangs_up(line, %{reason: {:remote, :closed}})
      assert %{"reason" => "provider_unreachable"} = ended(dictation)
      refute_received {:vendor_dial, _session, _ref, _url, _headers}
    end

    test "that then cannot be made is no loss to the dictation that waits for it", ctx do
      dictation = prepare(ctx)
      {session, ref, _url, _headers} = VendorSocket.dialled()
      begin(dictation)
      :ok = Dictation.audio(dictation, @second)
      send(session, {ref, {:refuse, %WebSockex.ConnError{original: :nxdomain}}})

      {session, ref, url, _headers} = VendorSocket.dialled()
      assert url == @openai
      :ok = Dictation.audio(dictation, @second)
      :ok = Dictation.finish(dictation)
      send(session, {ref, :open})
      assert_receive {:vendor_open, ^ref, socket}, @arrival_ms
      line = %{session: session, socket: socket}
      assert audio_until_commit(line) == 96_000
      says(line, "completed", "Tell Anna.")
      assert_text(dictation, "Tell Anna.")
      assert_done(dictation)
    end

    test "that then cannot be made is made again once, and that one's failure is the end", ctx do
      dictation = prepare(ctx)
      {session, ref, _url, _headers} = VendorSocket.dialled()
      begin(dictation)
      send(session, {ref, {:refuse, %WebSockex.ConnError{original: :nxdomain}}})
      _session = VendorSocket.refuse(%WebSockex.RequestError{code: 401, message: "no"})
      assert %{"reason" => "provider_refused"} = ended(dictation)
      refute_received {:vendor_dial, _session, _ref, _url, _headers}
    end

    # Seven seconds is a full line's; the first ping is due fifteen later.
    test "that took long to make is as good as any from when it is there", ctx do
      dictation = prepare(ctx)
      {session, ref, _url, _headers} = VendorSocket.dialled()
      pass(ctx, 7_000)
      send(session, {ref, :open})
      await_session(dictation, session)
      pass(ctx, 15_000)
      :ok = Dictation.prepare_again(dictation)
      begin(dictation)
      assert %{session: ^session} = :sys.get_state(dictation)
      refute_dialled(dictation)
    end

    test "is kept when it is asked for again, for five minutes from then", ctx do
      {dictation, line} = ready(ctx)
      %{keeping: %{unasked: first, too_old: age}} = :sys.get_state(dictation)
      assert left(first) in 240_001..300_000
      assert left(age) in 2_640_001..2_700_000

      :ok = Dictation.prepare_again(dictation)
      %{keeping: %{unasked: second, too_old: ^age}} = :sys.get_state(dictation)
      assert first != second
      fire(dictation, :unasked, first)
      assert %{session: session} = :sys.get_state(dictation)
      assert session == line.session
      refute_dialled(dictation)
    end
  end

  describe "one that is let go" do
    test "at 45 minutes, and after five that nobody asked for it", ctx do
      for name <- [:too_old, :unasked] do
        {dictation, line} = ready(ctx)
        fire(dictation, name, :sys.get_state(dictation).keeping[name])
        assert_ended(line)
        starts_afresh(dictation)
      end
    end

    test "when no dictation is near any more, and is made again when one is", ctx do
      {dictation, line} = ready(ctx)
      :ok = Dictation.release(dictation)
      assert_ended(line)
      assert %{keeping: keeping} = :sys.get_state(dictation)
      assert keeping == %{}
      refute_dialled(dictation)

      # Nothing to let go is nothing to do.
      :ok = Dictation.release(dictation)
      :ok = Dictation.prepare_again(dictation)
      line = VendorSocket.accept()
      begin(dictation)
      assert %{session: session} = settle(line, dictation)
      assert session == line.session
    end

    test "while it is being made is ended as soon as it is there", ctx do
      dictation = prepare(ctx)
      :ok = Dictation.release(dictation)
      _state = :sys.get_state(dictation)
      line = VendorSocket.accept()
      assert_ended(line)
      starts_afresh(dictation)
    end

    test "goes with its connection" do
      test = self()

      connection =
        spawn(fn ->
          {:ok, dictation} = Dictation.prepare(stream: [socket_mod: VendorSocket])
          send(test, {:prepared, dictation})
          receive do: (:leave -> :ok)
        end)

      assert_receive {:prepared, dictation}, @arrival_ms
      line = VendorSocket.accept()
      monitors = for pid <- [dictation, line.session], do: Process.monitor(pid)
      send(connection, :leave)
      for ref <- monitors, do: assert_receive({:DOWN, ^ref, :process, _pid, _reason}, @arrival_ms)
    end
  end

  describe "one that is lost" do
    test "is not made again until it is asked for, and nobody is told", ctx do
      {dictation, line} = ready(ctx)
      VendorSocket.hangs_up(line, %{reason: {:remote, :closed}})
      assert_ended(line)
      await_none(dictation)
      assert %{session: nil} = :sys.get_state(dictation)
      refute_dialled(dictation)

      :ok = Dictation.prepare_again(dictation)
      _line = VendorSocket.accept()
      assert_nothing_said(dictation)
    end

    test "is no loss to a dictation that starts without it", ctx do
      {dictation, line} = ready(ctx)
      Process.exit(line.session, :kill)
      await_none(dictation)
      starts_afresh(dictation)
    end

    test "because the provider does not answer a ping, is let go", ctx do
      {dictation, line} = ready(ctx)
      %{beat: {token, _timer}} = :sys.get_state(line.session)
      send(line.session, {:ping, token})
      assert VendorSocket.next_heard(line) == :ping
      %{beat: {token, _timer}} = :sys.get_state(line.session)
      send(line.session, {:unanswered, token})
      assert_ended(line)
      await_none(dictation)
      starts_afresh(dictation)
    end

    # Refused inside the connection, before the task that made it has said so.
    test "before it is handed over is told by why, not as a crash" do
      start_supervised!({Task.Supervisor, name: :early_dictation_tasks})
      stream = [socket_mod: RefusedAtOnce]
      opts = [stream: stream, task_supervisor: :early_dictation_tasks]
      {:ok, dictation} = Dictation.start("d1", opts)

      assert_receive {:companion_dictation, ^dictation, %{"t" => "dictation_started"}},
                     @arrival_ms

      {session, ref, _url, _headers} = VendorSocket.dialled()

      [task] = Task.Supervisor.children(:early_dictation_tasks)
      true = :erlang.suspend_process(task)
      stream = Process.monitor(session)
      send(session, {ref, :open})
      assert_receive {:DOWN, ^stream, :process, _session, :normal}, @arrival_ms
      assert %{opening: opening} = :sys.get_state(dictation)
      assert is_reference(opening)
      true = :erlang.resume_process(task)

      assert %{"reason" => "provider_refused"} = ended(dictation)
    end
  end

  describe "one that is out of date" do
    test "in its key, its address or its provider is not used", ctx do
      eu = [base_url: "https://eu.api.openai.com/v1"]
      both = [deepgram_api_key: "dg", openai_api_key: "sk-one"]

      for {openai, backend, keys, provider, url, key} <- [
            {[], :openai, [openai_api_key: "sk-two"], "OpenAI", @openai, "Bearer sk-two"},
            {eu, :openai, [openai_api_key: "sk-one"], "OpenAI",
             "wss://eu.api.openai.com/v1/realtime?intent=transcription", "Bearer sk-one"},
            {[], :deepgram, both, "Deepgram", "wss://api.deepgram.com/", "Token dg"}
          ] do
        Application.put_env(:fermix_core, :providers, [])
        choose(:openai, openai_api_key: "sk-one")
        {dictation, line} = ready(ctx)

        Application.put_env(:fermix_core, :providers, openai: openai)
        choose(backend, keys)
        next = starts_afresh(dictation, provider)
        assert String.starts_with?(next.url, url)
        assert [{"Authorization", ^key} | _rest] = next.headers
        assert_ended(line)
      end
    end

    test "is made again when it is asked for, the old one's end changing nothing", ctx do
      {dictation, line} = ready(ctx)
      choose(:openai, openai_api_key: "sk-two")
      :ok = Dictation.prepare_again(dictation)
      next = VendorSocket.accept()
      assert next.headers == [{"Authorization", "Bearer sk-two"}]
      assert_ended(line)

      begin(dictation)
      assert %{session: session} = settle(next, dictation)
      assert session == next.session
      refute_dialled(dictation)
    end

    test "while it is being made gives way to one that is not", ctx do
      dictation = prepare(ctx)
      {session, ref, _url, _headers} = VendorSocket.dialled()
      choose(:openai, openai_api_key: "sk-two")
      :ok = Dictation.prepare_again(dictation)
      next = VendorSocket.accept()
      assert next.headers == [{"Authorization", "Bearer sk-two"}]

      # The first is there now, says that it failed, and is nobody's.
      send(session, {ref, :open})
      assert_receive {:vendor_open, ^ref, _socket}, @arrival_ms
      send(dictation, {:transcript_stream_error, session, {:refused, "invalid_api_key"}})
      stream = Process.monitor(session)
      assert_receive {:DOWN, ^stream, :process, ^session, _reason}, @arrival_ms

      begin(dictation)
      says(next, "delta", "still here")
      assert_text(dictation, "still here")
    end

    test "in that its key is gone, ends the dictation as it always did", ctx do
      {dictation, line} = ready(ctx)
      choose(:openai)
      :ok = Dictation.begin(dictation, "d1")
      assert %{"reason" => "not_configured"} = ended(dictation)
      assert_ended(line)
      refute_received {:vendor_dial, _session, _ref, _url, _headers}
    end
  end

  describe "a computer that slept" do
    test "has no use for the connection it had, which gave no sign of life since", ctx do
      {dictation, line} = ready(ctx)
      pass(ctx, 20_001)
      starts_afresh(dictation)
      assert_ended(line)
    end

    test "makes another as soon as one is asked for", ctx do
      {dictation, line} = ready(ctx)
      pass(ctx, 8 * 60 * 60_000)
      :ok = Dictation.prepare_again(dictation)
      _next = VendorSocket.accept()
      assert_ended(line)
    end

    test "is told apart from one that did not: a sign of life counts from when it came", ctx do
      {dictation, line} = ready(ctx)
      pass(ctx, 15_000)
      VendorSocket.pongs(line)
      _state = settle(line, dictation)
      pass(ctx, 20_000)
      begin(dictation)
      assert %{session: session} = settle(line, dictation)
      assert session == line.session
      refute_dialled(dictation)
    end

    test "does not wait for a connection it was making when it went to sleep", ctx do
      dictation = prepare(ctx)
      {_asleep, _ref, _url, _headers} = VendorSocket.dialled()
      pass(ctx, 20_001)
      starts_afresh(dictation)
    end

    # The clock a timer goes by stands still while a Mac sleeps.
    test "is judged by the operating system's clock unless a test says otherwise" do
      {:ok, dictation} = Dictation.prepare(stream: [socket_mod: VendorSocket])
      _line = VendorSocket.accept()
      %{now: now} = :sys.get_state(dictation)
      before = System.os_time(:millisecond)
      assert now.() in before..System.os_time(:millisecond)
      assert Function.info(now, :module) == {:module, Dictation}
    end
  end

  describe "a provider whose connection cannot wait" do
    test "is not connected to, and its dictation is as it was", ctx do
      choose(:deepgram, deepgram_api_key: "dg", openai_api_key: "sk-one")
      dictation = prepare(ctx)
      :ok = Dictation.prepare_again(dictation)
      assert %{early: nil} = :sys.get_state(dictation)
      refute_dialled(dictation)
      assert %{url: "wss://api.deepgram.com/" <> _listen} = starts_afresh(dictation, "Deepgram")
    end

    test "is not, either, when it has no key or none is chosen", ctx do
      for backend <- [:openai, nil] do
        choose(backend)
        dictation = prepare(ctx)
        assert %{early: nil} = :sys.get_state(dictation)
        refute_dialled(dictation)
        :ok = Dictation.begin(dictation, "d1")
        assert %{"reason" => "not_configured"} = ended(dictation)
      end
    end

    test "is not kept from before it was chosen", ctx do
      {dictation, line} = ready(ctx)
      choose(:deepgram, deepgram_api_key: "dg", openai_api_key: "sk-one")
      :ok = Dictation.prepare_again(dictation)
      assert_ended(line)
      refute_dialled(dictation)
    end
  end

  describe "what is in the log" do
    test "one line when it starts failing, and one when it works again", ctx do
      log =
        logged(fn ->
          dictation = prepare(ctx)
          refuse(dictation)
          :ok = Dictation.prepare_again(dictation)
          refuse(dictation)
          :ok = Dictation.prepare_again(dictation)
          line = VendorSocket.accept()

          # Connected, and refused inside the connection: it does not work yet.
          VendorSocket.says(line, %{type: "error", error: %{code: "invalid_api_key"}})
          await_none(dictation)
          :ok = Dictation.prepare_again(dictation)
          line = VendorSocket.accept()

          for _sign <- 1..2 do
            VendorSocket.pongs(line)
            settle(line, dictation)
          end
        end)

      assert [[failed], [works]] = Regex.scan(~r/dictation's early connection .*/, log)
      assert failed =~ "failed: unreachable (ws_start_failed), provider: OpenAI"
      assert works =~ "works again"
      refute log =~ "sk-one"
    end

    test "nothing when it was let go", ctx do
      log =
        logged(fn ->
          {dictation, line} = ready(ctx)
          :ok = Dictation.release(dictation)
          assert_ended(line)
          _state = :sys.get_state(dictation)
        end)

      refute log =~ "early connection"
    end

    test "and no crash shows the key, or what it was compared by", ctx do
      {dictation, _line} = ready(ctx)
      %{early: %{settings: {_backend, digest}}} = :sys.get_state(dictation)

      log =
        logged(fn ->
          GenServer.cast(dictation, :nothing_it_knows)
          assert_gone(dictation)
        end)

      assert log =~ "handle_cast(:nothing_it_knows"
      refute log =~ "sk-one"
      refute log =~ inspect(digest)
    end
  end

  defp choose(backend, keys \\ [])
  defp choose(nil, keys), do: Application.put_env(:fermix_core, :transcription, keys)

  defp choose(backend, keys) do
    config = [backend: Atom.to_string(backend)] ++ keys
    Application.put_env(:fermix_core, :transcription, config)
  end

  defp pass(%{clock: clock}, ms), do: :atomics.add(clock, 1, ms)

  defp prepare(%{clock: clock}) do
    now = fn -> :atomics.get(clock, 1) end
    {:ok, dictation} = Dictation.prepare(stream: [socket_mod: VendorSocket], now: now)
    # What a test ends without taking is nothing to the next one.
    on_exit(fn -> Process.exit(dictation, :kill) end)
    dictation
  end

  # Its provider is connected, told what the connection is for, and it waits.
  defp ready(ctx) do
    dictation = prepare(ctx)
    line = VendorSocket.accept()
    assert {:text, setup} = VendorSocket.next_heard(line)
    assert Jason.decode!(setup)["type"] == "session.update"
    assert %{phase: :waiting} = :sys.get_state(line.session)
    await_session(dictation, line.session)
    {dictation, line}
  end

  # The task that connected hands the session over, and is gone when it has.
  defp await_session(dictation, session) do
    await("the session was never handed over", fn ->
      case :sys.get_state(dictation) do
        %{session: ^session} -> true
        %{opening: opening} when is_reference(opening) -> false
      end
    end)
  end

  # Asks until it is so. The bound is on a message that is on its way.
  defp await(missing, so?, by \\ System.monotonic_time(:millisecond) + @arrival_ms) do
    cond do
      so?.() -> :ok
      System.monotonic_time(:millisecond) > by -> flunk(missing)
      true -> await(missing, so?, by)
    end
  end

  defp begin(dictation, provider \\ "OpenAI") do
    :ok = Dictation.begin(dictation, "d1")
    assert_receive {:companion_dictation, ^dictation, started}, @arrival_ms

    assert started == %{
             "t" => "dictation_started",
             "dictation_id" => "d1",
             "provider" => provider
           }
  end

  # The start makes a connection of its own, and it is an ordinary one.
  defp starts_afresh(dictation, provider \\ "OpenAI") do
    begin(dictation, provider)
    line = VendorSocket.accept()
    assert %{phase: :streaming} = :sys.get_state(line.session)
    await_session(dictation, line.session)
    line
  end

  defp refuse(dictation) do
    VendorSocket.refuse(%WebSockex.ConnError{original: :nxdomain})
    await_none(dictation)
  end

  # It has heard that the one it had, or was having made, is lost.
  defp await_none(dictation) do
    await("it never heard that its connection is lost", fn ->
      is_nil(:sys.get_state(dictation).early)
    end)
  end

  defp fire(dictation, name, {token, _timer}), do: send(dictation, {:let_go, name, token})
  defp left({_token, timer}), do: Process.read_timer(timer)

  # Everything sent so far has been handled, by the stream and then here.
  defp settle(line, dictation) do
    _session = :sys.get_state(line.session)
    :sys.get_state(dictation)
  end

  defp says(line, "delta", words),
    do: VendorSocket.says(line, %{type: @event <> "delta", item_id: "i", delta: words})

  defp says(line, "completed", words),
    do: VendorSocket.says(line, %{type: @event <> "completed", item_id: "i", transcript: words})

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

  defp assert_text(dictation, text) do
    assert_receive {:companion_dictation, ^dictation, event}, @arrival_ms
    assert event == %{"t" => "dictation_text", "dictation_id" => "d1", "text" => text}
    :ok = Dictation.written(dictation)
  end

  defp assert_done(dictation) do
    assert ended(dictation) == %{
             "t" => "dictation_ended",
             "dictation_id" => "d1",
             "reason" => "done"
           }
  end

  defp ended(dictation) do
    assert_receive {:companion_dictation, ^dictation, %{"t" => "dictation_ended"} = event},
                   @arrival_ms

    assert_gone(dictation)
    event
  end

  defp assert_nothing_said(dictation) do
    _state = :sys.get_state(dictation)
    refute_received {:companion_dictation, ^dictation, _event}
  end

  # Nothing is being connected, and nothing was.
  defp refute_dialled(dictation) do
    assert %{opening: nil} = :sys.get_state(dictation)
    refute_received {:vendor_dial, _session, _ref, _url, _headers}
  end

  defp assert_ended(line) do
    session = line.session
    ref = Process.monitor(session)
    assert_receive {:DOWN, ^ref, :process, ^session, reason}, @arrival_ms
    assert reason in [:normal, :noproc]
  end

  defp assert_gone(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, @arrival_ms
  end

  # What `fun` logs at any level, which the suite's own level hides.
  defp logged(fun) do
    standing = Logger.level()
    on_exit(fn -> Logger.configure(level: standing) end)
    Logger.configure(level: :debug)
    capture_log(fun)
  end

  defp restore(key, nil), do: Application.delete_env(:fermix_core, key)
  defp restore(key, value), do: Application.put_env(:fermix_core, key, value)
end
