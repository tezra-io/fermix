defmodule FermixCore.Realtime.OpenAILiveRtcTest do
  # OpenAILiveRtc against a stand-in for the fermix-webrtc helper: a small
  # Perl script, written for each test, that speaks the helper protocol the
  # way the test sets it up and writes every op it reads to a log the test
  # inspects; and a local Bandit server standing in for OpenAI's create. The
  # real helper never runs here. Every key and SDP is invented.
  #
  # async: false, because tests assert what the log does not hold.
  use ExUnit.Case, async: false

  alias FermixCore.Net.Egress
  alias FermixCore.Realtime.Config
  alias FermixCore.Realtime.OpenAILiveClient
  alias FermixCore.Realtime.OpenAILiveRtc
  alias FermixCore.Realtime.OpenAILiveRtc.Protocol

  @moduletag :tmp_dir
  @moduletag :capture_log
  # What the stand-in says is a Perl process's work, which on a loaded runner
  # can take longer than the suite's 2 s: every wait on it takes this bound.
  @helper_ms 10_000
  @poll_ms 20
  # The client's timers here: none fires by itself, and a test that needs one
  # delivers its expiry by hand.
  @never_ms 3_600_000
  @api_key "sk-invented-rtc-key-0001"
  @direct Egress.new([])

  @offer_sdp "v=0\r\no=- 4518726730184459922 1797664943 IN IP4 0.0.0.0\r\ns=-\r\n"
  @answer_sdp "v=0\r\no=- 794215324097187443 1797664943 IN IP4 0.0.0.0\r\ns=-\r\n"
  @hello ~s({"event":"hello","protocol_version":1,"helper_version":"0.1.0"})
  @connected ~s({"event":"connected"})
  @started ~s({"event":"received","payload":{"type":"session.started",) <>
             ~s("session":{"id":"live_InventedRtc01","expires_at":1060}}})
  @closed ~s({"event":"received","payload":{"type":"session.closed",) <>
            ~s("reason":"close_requested","usage":{"seconds":12.5}}})
  @channel_closed ~s({"event":"failed","reason":"channel_closed"})
  @voice Base.encode64(:binary.copy(<<1, 0>>, 480))

  defmodule FakeOpenAI do
    @moduledoc false
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, %{test: test, hang: true}) do
      {:ok, raw, conn} = read_body(conn)
      send(test, {:openai_saw, conn.method, conn.request_path, conn.req_headers, raw})

      # A create OpenAI never answers: the client's own bound ends it.
      receive do
        :never -> conn
      end
    end

    # Each create takes the next reply, in order.
    def call(conn, %{test: test, replies: replies}) do
      {status, body} = Agent.get_and_update(replies, fn [reply | rest] -> {reply, rest} end)
      call(conn, %{test: test, status: status, body: body})
    end

    def call(conn, %{test: test, status: status, body: body}) do
      {:ok, raw, conn} = read_body(conn)
      send(test, {:openai_saw, conn.method, conn.request_path, conn.req_headers, raw})

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, body)
    end
  end

  setup %{tmp_dir: dir} do
    clock = start_supervised!({Agent, fn -> 1_000 end})
    %{log: Path.join(dir, "ops.log"), seen: Path.join(dir, "seen.txt"), clock: clock}
  end

  defp openai!(status \\ 201, body \\ nil),
    do: serve!(%{test: self(), status: status, body: body || created_body()})

  defp created_body do
    Jason.encode!(%{
      "session" => %{"id" => "live_InventedRtc01"},
      "transport" => %{"type" => "webrtc", "sdp" => @answer_sdp}
    })
  end

  defp replying_openai!(replies) do
    agent = start_supervised!({Agent, fn -> replies end}, id: make_ref())
    serve!(%{test: self(), replies: agent})
  end

  defp hanging_openai!, do: serve!(%{test: self(), hang: true})

  defp serve!(plug_opts) do
    server =
      start_supervised!(
        {Bandit, plug: {FakeOpenAI, plug_opts}, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: make_ref()
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}"
  end

  # The stand-in: writes the names of its environment and its argument count
  # to `seen`, says `hello` (or exits with `exit_at_start`), then logs each op
  # it reads. `open` gets `on_open` (the offer), `answer` gets `on_answer`
  # (`connected`), a `send` whose payload is `session.close` gets `on_close`,
  # then exits 0 as the helper does after `failed`, and `close` or the end of
  # stdin exits 0.
  defp fake(ctx, opts) do
    script = """
    #!/usr/bin/perl
    use strict; use warnings;
    $| = 1;
    open(my $log, '>>', q{#{ctx.log}}) or die;
    $log->autoflush(1);
    open(my $seen, '>', q{#{ctx.seen}}) or die;
    print $seen join(",", sort keys %ENV) . "\\n" . scalar(@ARGV);
    close($seen);
    #{start(opts)}
    while (my $line = <STDIN>) {
      print $log $line;
      if ($line =~ /^\\{"op":"open"/) {
        #{say(Keyword.get(opts, :on_open, [offer()]))}
      } elsif ($line =~ /^\\{"op":"answer"/) {
        #{say(Keyword.get(opts, :on_answer, [@connected]))}
        #{exit_after(Keyword.get(opts, :exit_after_answer))}
        #{pause(Keyword.get(opts, :pause_after_answer_ms))}
      } elsif ($line =~ /^\\{"op":"send"/ && $line =~ /"type":"session\\.close"/) {
        #{say(Keyword.get(opts, :on_close, [@closed, @channel_closed]))}
        exit 0;
      } elsif ($line =~ /^\\{"op":"close"/) {
        #{pause(Keyword.get(opts, :close_pause_ms))}
        #{mark(Keyword.get(opts, :close_marker))}
        exit 0;
      }
    }
    exit 0;
    """

    path = Path.join(ctx.tmp_dir, "fermix-webrtc")
    File.write!(path, script)
    File.chmod!(path, 0o755)
    path
  end

  defp start(opts) do
    case Keyword.fetch(opts, :exit_at_start) do
      {:ok, code} -> "exit #{code};"
      :error -> say(List.wrap(Keyword.get(opts, :hello, @hello)))
    end
  end

  defp exit_after(nil), do: ""
  defp exit_after(code), do: "exit #{code};"

  # A helper busy for a while (preparing a still) reads nothing meanwhile.
  defp pause(nil), do: ""
  defp pause(ms), do: "select(undef, undef, undef, #{ms / 1_000});"

  # A file the stand-in writes as it exits by itself, which a killed one never does.
  defp mark(nil), do: ""
  defp mark(path), do: "open(my $mark, '>', q{#{path}}) or die; close($mark);"

  # Each line as hex, so no text a test hands the stand-in needs Perl quoting.
  defp say(lines) do
    Enum.map_join(lines, "\n", fn line ->
      ~s|print pack("H*", "#{Base.encode16(line)}") . "\\n";|
    end)
  end

  defp offer, do: Jason.encode!(%{"event" => "offer", "sdp" => @offer_sdp})

  defp failed(reason, detail),
    do: Jason.encode!(%{"event" => "failed", "reason" => reason, "detail" => detail})

  defp audio_event, do: Jason.encode!(%{"event" => "audio", "pcm" => @voice})

  defp start_client(ctx, fake_opts, opts \\ []) do
    {:ok, client} = OpenAILiveRtc.start_link(client_opts(ctx, fake_opts, opts))
    monitor!(client)
    client
  end

  defp client_opts(ctx, fake_opts, opts) do
    defaults = [
      url: Keyword.get_lazy(opts, :url, fn -> openai!() end),
      headers: OpenAILiveClient.headers(@api_key),
      parent: self(),
      egress: @direct,
      binary_path: fake(ctx, fake_opts),
      os_type: {:unix, :linux},
      clock: fn -> Agent.get(ctx.clock, & &1) end,
      hello_timeout_ms: @never_ms,
      offer_timeout_ms: @never_ms,
      create_timeout_ms: @never_ms,
      connect_timeout_ms: @never_ms,
      exit_grace_ms: @never_ms
    ]

    Keyword.merge(defaults, Keyword.delete(opts, :url))
  end

  defp session_start do
    %{
      type: "session.start",
      event_id: "ev_invented_1",
      session: %{
        model: "gpt-live-1.2",
        instructions: "Speak briefly.",
        audio: %{format: %{type: "audio/pcm", rate: 24_000}, output: %{voice: "marin"}},
        delegation: %{type: "client"},
        store: false
      }
    }
  end

  defp session_start_with_input do
    chat = [%{type: "message", role: "user", content: [%{type: "input_text", text: "Invented."}]}]
    put_in(session_start(), [:session, :input], chat)
  end

  defp input_refusal(param) do
    Jason.encode!(%{
      "error" => %{
        "message" => "Invented: the chat said something refused.",
        "type" => "invalid_request_error",
        "code" => "invented_input",
        "param" => param
      }
    })
  end

  # A client through the create to `connected`.
  defp connected_client(ctx, fake_opts \\ [], opts \\ []) do
    client =
      start_client(ctx, Keyword.put_new(fake_opts, :on_answer, [@connected, @started]), opts)

    assert :ok = OpenAILiveRtc.send_event(client, session_start())

    assert_receive {:openai_live_event, {:session_started, %{id: "live_InventedRtc01"}}},
                   @helper_ms

    client
  end

  defp monitor!(pid) do
    ref = Process.monitor(pid)
    {:monitored_by, watchers} = Process.info(pid, :monitored_by)
    assert self() in watchers
    ref
  end

  defp assert_down(client) do
    assert_receive {:DOWN, _ref, :process, ^client, :normal}, @helper_ms
  end

  # The ops the stand-in read, in order: whole lines only, as it may be part
  # way through writing a long one.
  defp ops(ctx) do
    case File.read(ctx.log) do
      {:ok, text} -> text |> String.split("\n") |> Enum.drop(-1) |> Enum.map(&Jason.decode!/1)
      {:error, :enoent} -> []
    end
  end

  defp op_names(ctx), do: Enum.map(ops(ctx), & &1["op"])

  defp await_ops(ctx, done?, attempts \\ div(@helper_ms, @poll_ms)) do
    ops = ops(ctx)

    cond do
      done?.(ops) ->
        ops

      attempts == 0 ->
        flunk("the stand-in never read what the test waited for: #{inspect(op_names(ctx))}")

      true ->
        # sleep: polls a file the stand-in writes, which tells no process
        Process.sleep(@poll_ms)
        await_ops(ctx, done?, attempts - 1)
    end
  end

  defp await_op(ctx, name), do: await_ops(ctx, fn ops -> Enum.any?(ops, &(&1["op"] == name)) end)

  defp count_ops(ctx, name, count),
    do: await_ops(ctx, fn ops -> Enum.count(ops, &(&1["op"] == name)) >= count end)

  describe "the connection" do
    test "the offer and the session's start make the create, and the answer the connection",
         ctx do
      client = start_client(ctx, on_answer: [@connected, @started])

      assert [%{"op" => "open", "video" => true}] = await_op(ctx, "open")
      assert :ok = OpenAILiveRtc.send_event(client, session_start())

      assert_receive {:openai_saw, "POST", "/v1/live/sessions", headers, raw}, @helper_ms
      assert {"authorization", "Bearer " <> @api_key} in headers

      assert Jason.decode!(raw) == %{
               "session" => %{
                 "model" => "gpt-live-1.2",
                 "instructions" => "Speak briefly.",
                 "audio" => %{"output" => %{"voice" => "marin"}},
                 "delegation" => %{"type" => "client"},
                 "store" => false
               },
               "transport" => %{"type" => "webrtc", "sdp" => @offer_sdp}
             }

      assert_receive {:openai_live_event,
                      {:session_started, %{id: "live_InventedRtc01", expires_at: 1_060}}},
                     @helper_ms

      assert %{"op" => "answer", "sdp" => @answer_sdp} =
               ctx |> await_op("answer") |> Enum.find(&(&1["op"] == "answer"))
    end

    test "a refused chat is told by its field alone, and the next start makes the create again",
         ctx do
      url = replying_openai!([{400, input_refusal("session.input[0]")}, {201, created_body()}])
      client = start_client(ctx, [on_answer: [@connected, @started]], url: url)
      await_op(ctx, "open")

      assert :ok = OpenAILiveRtc.send_event(client, session_start_with_input())
      assert_receive {:openai_saw, "POST", _path, _headers, first}, @helper_ms
      assert %{"session" => %{"input" => [_item]}} = Jason.decode!(first)

      assert_receive {:openai_live_event, {:error, refusal}}, @helper_ms

      assert refusal == %{
               "type" => "invalid_request_error",
               "code" => "invented_input",
               "param" => "session.input[0]"
             }

      refute_received {:openai_live_disconnect, _end}

      assert :ok = OpenAILiveRtc.send_event(client, session_start())
      assert_receive {:openai_saw, "POST", _path, _headers, second}, @helper_ms
      refute Map.has_key?(Jason.decode!(second)["session"], "input")

      assert_receive {:openai_live_event, {:session_started, _session}}, @helper_ms
      assert ["open", "answer"] = ctx |> await_op("answer") |> Enum.map(& &1["op"])
    end

    test "a refusal of any other field, or of a start with no chat, is the call's end", ctx do
      for {start, param, log} <- [
            {session_start_with_input(), "session.instructions", "instructions.log"},
            {session_start(), "session.input[0]", "no_chat.log"}
          ] do
        ctx = %{ctx | log: Path.join(ctx.tmp_dir, log)}
        url = openai!(400, input_refusal(param))
        client = start_client(ctx, [], url: url)
        await_op(ctx, "open")

        assert :ok = OpenAILiveRtc.send_event(client, start)

        assert_receive {:openai_live_disconnect, %{reason: :provider_refused, detail: detail}},
                       @helper_ms

        assert detail =~ "OpenAI refused the call's session (HTTP 400)."
        assert_down(client)
      end
    end

    # The session is built once, by the WebSocket's `session.start`: what the
    # create posts is that session, less the audio format WebRTC negotiates,
    # so a field added there reaches this connection or fails here.
    test "the create posts the session session.start opens, less its audio format", ctx do
      config =
        Config.normalize(
          enabled: true,
          engine: "openai_live",
          model: "gpt-live-1.2",
          voice: "cedar"
        )

      chat = session_start_with_input().session.input
      start = OpenAILiveClient.session_start_event(config, "Invented rules.", input: chat)
      client = start_client(ctx, [])
      await_op(ctx, "open")

      assert :ok = OpenAILiveRtc.send_event(client, start)
      assert_receive {:openai_saw, "POST", _path, _headers, raw}, @helper_ms

      session = start.session |> Map.update!(:audio, &Map.delete(&1, :format))
      assert Jason.decode!(raw)["session"] == session |> Jason.encode!() |> Jason.decode!()
    end

    test "the helper runs with no arguments and an empty environment", ctx do
      _client = start_client(ctx, [])
      await_op(ctx, "open")

      assert File.read!(ctx.seen) == "\n0"
    end

    test "before connected only the one session.start is taken", ctx do
      client = start_client(ctx, on_answer: [])
      await_op(ctx, "open")

      append = OpenAILiveClient.instructions_append_event("ev_1", nil, "Invented.") |> elem(1)
      assert OpenAILiveRtc.send_event(client, append) == {:error, :provider_not_connected}
      assert :ok = OpenAILiveRtc.send_event(client, session_start())

      assert OpenAILiveRtc.send_event(client, session_start()) ==
               {:error, :session_already_started}

      await_op(ctx, "answer")
      refute "send" in op_names(ctx)
    end

    test "events, the voice and the microphone are relayed once connected", ctx do
      client = connected_client(ctx, on_answer: [@connected, @started, audio_event()])

      assert_receive {:openai_live_event, {:audio_delta, @voice}}, @helper_ms

      {_id, append} = OpenAILiveClient.instructions_append_event("ev_2", nil, "Invented note.")
      assert :ok = OpenAILiveRtc.send_event(client, append)
      mic = :binary.copy(<<7, 0>>, 2_400)
      assert :ok = OpenAILiveRtc.send_event(client, OpenAILiveClient.audio_append_event(mic))

      ops = count_ops(ctx, "audio", 1)

      assert %{
               "payload" => %{
                 "type" => "session.instructions.append",
                 "content" => "Invented note."
               }
             } =
               Enum.find(ops, &(&1["op"] == "send"))

      assert %{"pcm" => pcm} = Enum.find(ops, &(&1["op"] == "audio"))
      assert Base.decode64!(pcm) == mic
    end

    test "a picture waits for the connection, the newest only, and goes as it comes up", ctx do
      client = start_client(ctx, on_answer: [])
      await_op(ctx, "open")
      {older, _w, _h} = picture_fixture()
      :ok = OpenAILiveRtc.picture(client, older, 64, 48)
      :ok = OpenAILiveRtc.picture_off(client)
      {jpeg, width, height} = picture_fixture()
      :ok = OpenAILiveRtc.picture(client, jpeg, width, height)
      assert :ok = OpenAILiveRtc.send_event(client, session_start())
      await_op(ctx, "answer")

      refute "picture" in op_names(ctx)

      send_connected(client)
      ops = await_op(ctx, "picture")

      assert [%{"jpeg" => sent, "width" => 64, "height" => 48}] =
               Enum.filter(ops, &(&1["op"] == "picture"))

      assert Base.decode64!(sent) == jpeg
      :ok = OpenAILiveRtc.picture_off(client)
      await_op(ctx, "picture_off")
    end

    # A still near the wire's 60 KiB is a line longer than the pipe takes at
    # once: while the helper is busy the port holds the rest, and the op
    # right behind it waits for that rather than reading a helper that
    # stopped reading.
    test "a large still and the op right behind it both reach the helper", ctx do
      client = connected_client(ctx, pause_after_answer_ms: 1_000)
      {jpeg, width, height} = large_picture(61_000)
      append = OpenAILiveClient.audio_append_event(:binary.copy(<<3, 0>>, 2_400))

      :ok = OpenAILiveRtc.picture(client, jpeg, width, height)
      assert :ok = OpenAILiveRtc.send_event(client, append)

      ops = await_op(ctx, "audio")
      assert [%{"jpeg" => sent}] = Enum.filter(ops, &(&1["op"] == "picture"))
      assert Base.decode64!(sent) == jpeg
      refute_received {:openai_live_disconnect, _status}
    end

    test "a helper that stopped reading is its own end", ctx do
      client = connected_client(ctx, pause_after_answer_ms: 60_000)
      {jpeg, width, height} = large_picture(61_000)

      # Past four of the longest lines queued, the port is busy.
      for _still <- 1..16, do: :ok = OpenAILiveRtc.picture(client, jpeg, width, height)

      assert_receive {:openai_live_disconnect, %{reason: :provider_disconnected, detail: detail}},
                     @helper_ms

      assert detail == OpenAILiveRtc.sentence({:crashed, :not_reading})
      assert_down(client)
    end

    # The session calls close as it ends, then exits; the helper still gets
    # its time to close the connection itself (here 300 ms of it).
    test "close returns once the helper has exited by itself", ctx do
      marker = Path.join(ctx.tmp_dir, "closed")
      test = self()
      fake_opts = [on_answer: [@connected, @started], close_pause_ms: 300, close_marker: marker]
      url = openai!()

      spawn(fn ->
        opts = client_opts(ctx, fake_opts, url: url, parent: self())
        {:ok, client} = OpenAILiveRtc.start_link(opts)
        ref = Process.monitor(client)
        :ok = OpenAILiveRtc.send_event(client, session_start())
        assert_receive {:openai_live_event, {:session_started, _session}}, @helper_ms
        :ok = OpenAILiveRtc.close(client)
        send(test, {:closed, File.exists?(marker)})
        assert_receive {:DOWN, ^ref, :process, ^client, reason}, @helper_ms
        send(test, {:client_down, reason})
      end)

      assert_receive {:closed, helper_gone?}, @helper_ms
      assert helper_gone?
      assert_receive {:client_down, :normal}, @helper_ms
    end

    test "close writes close and the client ends with no word to the session", ctx do
      client = connected_client(ctx)

      :ok = OpenAILiveRtc.close(client)

      await_op(ctx, "close")
      assert_down(client)
      refute_received {:openai_live_disconnect, _status}
    end

    # The session's own end: OpenAI's session.closed, then the channel the
    # helper sees close.
    test "a channel that closes after OpenAI's session.closed is the session's end", ctx do
      client = connected_client(ctx)

      assert :ok = OpenAILiveRtc.send_event(client, OpenAILiveClient.close_event("ev_close"))

      assert_receive {:openai_live_event, {:session_closed, "close_requested", 12.5}}, @helper_ms
      assert_down(client)
      refute_received {:openai_live_disconnect, _status}
    end
  end

  describe "the microphone" do
    test "the helper is never handed more than 200 ms ahead of its clock", ctx do
      client = connected_client(ctx)
      chunk = :binary.copy(<<3, 0>>, 2_400)
      append = OpenAILiveClient.audio_append_event(chunk)

      # The session's held start, released at once: the first 200 ms go.
      for _chunk <- 1..4, do: assert(:ok = OpenAILiveRtc.send_event(client, append))
      assert %{mic_dropped: 2} = :sys.get_state(client)

      # 100 ms later the helper has played one chunk, and takes one more.
      Agent.update(ctx.clock, &(&1 + 100))
      assert :ok = OpenAILiveRtc.send_event(client, append)
      assert %{mic_dropped: 2} = :sys.get_state(client)

      assert :ok = OpenAILiveRtc.send_event(client, append)
      assert %{mic_dropped: 3} = :sys.get_state(client)

      count_ops(ctx, "audio", 3)
      assert Enum.count(op_names(ctx), &(&1 == "audio")) == 3
    end

    test "what the helper may hold fits one audio op" do
      assert 200 * 48 <= Protocol.max_mic_bytes()
    end
  end

  describe "how a connection ends" do
    test "OpenAI's refusal of the create reaches the session in its own words", ctx do
      body =
        ~s({"error":{"message":"Invented: this key cannot start video sessions.",) <>
          ~s("type":"invalid_request_error","code":"invented_refusal"}})

      client = start_client(ctx, [], url: openai!(400, body))
      await_op(ctx, "open")
      assert :ok = OpenAILiveRtc.send_event(client, session_start())

      assert_receive {:openai_live_disconnect, %{reason: :provider_refused, detail: detail}},
                     @helper_ms

      assert detail ==
               "OpenAI refused the call's session (HTTP 400). " <>
                 "Invented: this key cannot start video sessions."

      await_op(ctx, "close")
      assert_down(client)
    end

    test "a create OpenAI does not answer in time is its own end", ctx do
      client = start_client(ctx, [], url: hanging_openai!())
      await_op(ctx, "open")
      assert :ok = OpenAILiveRtc.send_event(client, session_start())
      assert_receive {:openai_saw, "POST", "/v1/live/sessions", _headers, _raw}, @helper_ms

      %{timers: %{create: ref}} = :sys.get_state(client)
      send(client, {:timeout, ref, :create})

      assert_receive {:openai_live_disconnect, %{reason: :provider_refused, detail: detail}},
                     @helper_ms

      assert detail == OpenAILiveRtc.sentence({:create, :timeout})
      await_op(ctx, "close")
      assert_down(client)
    end

    test "a create that returns no answer is its own end", ctx do
      body = ~s({"session":{"id":"live_InventedRtc02"},"transport":{"type":"webrtc"}})
      client = start_client(ctx, [], url: openai!(201, body))
      await_op(ctx, "open")
      assert :ok = OpenAILiveRtc.send_event(client, session_start())

      assert_receive {:openai_live_disconnect, %{reason: :provider_refused, detail: detail}},
                     @helper_ms

      assert detail == OpenAILiveRtc.sentence({:create, :no_answer})
      assert_down(client)
    end

    test "a helper failure before connected is a refusal with the helper's words", ctx do
      client =
        start_client(ctx,
          on_answer: [failed("ice_failed", "no candidate pair answered within 8s")]
        )

      assert :ok = OpenAILiveRtc.send_event(client, session_start())

      assert_receive {:openai_live_disconnect, %{reason: :provider_refused, detail: detail}},
                     @helper_ms

      assert detail ==
               OpenAILiveRtc.sentence(
                 {:failed, :ice_failed, "no candidate pair answered within 8s"}
               )

      assert detail =~ "UDP"
    end

    test "a helper failure once connected is a disconnect with its own sentence", ctx do
      lost = failed("connection_lost", "nothing arrived from OpenAI for 8s")
      _client = connected_client(ctx, on_answer: [@connected, @started, lost])

      assert_receive {:openai_live_disconnect, %{reason: :provider_disconnected, detail: detail}},
                     @helper_ms

      assert detail =~ "the WebRTC connection was lost"
    end

    test "a helper error and its exit 1 are one end", ctx do
      error = ~s({"event":"error","code":"internal","message":"an invented fault"})
      client = start_client(ctx, on_answer: [error], exit_after_answer: 1)
      assert :ok = OpenAILiveRtc.send_event(client, session_start())

      assert_receive {:openai_live_disconnect,
                      %{detail: "The WebRTC helper failed. an invented fault"}},
                     @helper_ms

      assert_down(client)
      refute_received {:openai_live_disconnect, _second}
    end

    test "a helper that exits off the protocol's terms is a crash", ctx do
      client = start_client(ctx, exit_at_start: 3)

      assert_receive {:openai_live_disconnect, %{reason: :provider_refused, detail: detail}},
                     @helper_ms

      assert detail == "The WebRTC helper stopped unexpectedly (exit status 3)."
      assert_down(client)
    end

    test "a line that breaks the protocol ends the helper", ctx do
      client = start_client(ctx, hello: [@connected])

      assert_receive {:openai_live_disconnect, %{detail: detail}}, @helper_ms
      assert detail =~ "The WebRTC helper broke its protocol"
      assert_down(client)
    end

    test "no hello in time is its own end", ctx do
      client = start_client(ctx, hello: [])
      %{timers: %{hello: ref}} = :sys.get_state(client)

      send(client, {:timeout, ref, :hello})

      assert_receive {:openai_live_disconnect, %{detail: detail}}, @helper_ms
      assert detail == "The WebRTC helper did not start within 10 seconds."
      assert_down(client)
    end

    test "every helper failure reason has a sentence of its own" do
      sentences =
        Enum.map(Protocol.failure_reasons(), &OpenAILiveRtc.sentence({:failed, &1, nil}))

      assert length(Enum.uniq(sentences)) == length(Protocol.failure_reasons())
    end
  end

  describe "starting" do
    test "behind a proxy that would carry OpenAI's host nothing is spawned", ctx do
      proxied = Egress.new(proxy: "http://proxy.invented.test:3128")

      assert OpenAILiveRtc.start_link(
               url: OpenAILiveRtc.url(),
               headers: OpenAILiveClient.headers(@api_key),
               parent: self(),
               egress: proxied,
               binary_path: fake(ctx, []),
               os_type: {:unix, :linux}
             ) == {:error, :proxy_unsupported_transport}

      refute File.exists?(ctx.seen)
    end

    test "a build without the helper starts nothing", ctx do
      opts = [binary_path: Path.join(ctx.tmp_dir, "absent"), os_type: {:unix, :darwin}]

      refute OpenAILiveRtc.available?(opts)

      assert OpenAILiveRtc.start_link(
               [
                 url: OpenAILiveRtc.url(),
                 headers: OpenAILiveClient.headers(@api_key),
                 parent: self()
               ] ++
                 opts
             ) == {:error, :helper_missing}
    end

    test "the connection is available on macOS only, with the helper and the shim", ctx do
      binary = fake(ctx, [])
      shim = Path.join(ctx.tmp_dir, "disclaim")
      File.write!(shim, "")

      assert OpenAILiveRtc.available?(
               binary_path: binary,
               os_type: {:unix, :darwin},
               shim_path: shim
             )

      refute OpenAILiveRtc.available?(
               binary_path: binary,
               os_type: {:unix, :darwin},
               shim_path: nil
             )

      refute OpenAILiveRtc.available?(
               binary_path: binary,
               os_type: {:unix, :linux},
               shim_path: shim
             )
    end
  end

  # The stand-in answered the answer with nothing; the test says `connected`
  # for it, as the client's own port message.
  defp send_connected(client) do
    %{port: port} = :sys.get_state(client)
    send(client, {port, {:data, {:eol, @connected}}})
    :sys.get_state(client)
  end

  defp picture_fixture do
    %{"jpeg" => jpeg, "width" => width, "height" => height} =
      Path.expand("../../../priv/webrtc_helper/fixtures/picture.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()

    {Base.decode64!(jpeg), width, height}
  end

  # The fixture still grown to `size` bytes by a comment segment, which a
  # JPEG reader skips: its sides stay the fixture's.
  defp large_picture(size) do
    {<<0xFF, 0xD8, rest::binary>>, width, height} = picture_fixture()
    comment = size - byte_size(rest) - 6
    segment = <<0xFF, 0xFE, comment + 2::16>> <> :binary.copy("x", comment)
    {<<0xFF, 0xD8>> <> segment <> rest, width, height}
  end
end
