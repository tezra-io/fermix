defmodule FermixCore.PhoneCalls.Grok.SessionTest do
  @moduledoc """
  A Grok call's bridge (`PhoneCalls.Grok.Session`) against fakes the test
  speaks for: a voice socket whose frames go through the real decoder
  (`XAIRealtimeClient.decode_server_event/1`), a phone leg, a sleep guard,
  and an injected schedule and monotonic clock. The test is the call's
  creator (a process of its own) and its worker. Every expiry is delivered
  by hand and every wait is on an event. Every key, number, id and word is
  invented.
  """

  use ExUnit.Case, async: true

  alias FermixCore.PhoneCalls.Brief
  alias FermixCore.PhoneCalls.BriefText
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Grok.Session
  alias FermixCore.PhoneCalls.Grok.Voice
  alias FermixCore.PhoneCalls.Limits
  alias FermixCore.PhoneCalls.Prompt
  alias FermixCore.PhoneCalls.SecretScrub
  alias FermixCore.Realtime.XAIRealtimeClient
  alias FermixTestSupport.TelemetryCapture

  @api_key "xai-INVENTEDsessionKEY93zq"
  @password "INVENTEDtrunkPASS55wr"
  @instructions "You are an AI assistant making a phone call. INVENTED-INSTRUCTIONS"
  @now ~U[2031-03-04 15:00:00Z]
  @heard Base.encode64(:binary.copy(<<0xFF>>, 160))
  @said :binary.copy(<<0x11>>, 160)

  defmodule FakeXAI do
    @moduledoc false
    # The voice's socket: linked to the bridge as WebSockex is, so its end is
    # the bridge's EXIT; every event the bridge sends reaches the test.

    def start_link(opts) do
      test = Keyword.fetch!(opts, :test)

      case Keyword.get(opts, :refuse) do
        nil ->
          socket = spawn_link(fn -> loop(test) end)
          send(test, {:socket_opened, socket, opts})
          {:ok, socket}

        reason ->
          {:error, reason}
      end
    end

    def send_event(socket, event) do
      send(socket, {:send, event})
      :ok
    end

    def close(socket) do
      send(socket, :close)
      :ok
    end

    defp loop(test) do
      receive do
        {:send, event} ->
          send(test, {:xai_sent, Jason.decode!(Jason.encode!(event))})
          loop(test)

        :close ->
          send(test, {:xai_closed, self()})

        {:die, reason} ->
          exit(reason)
      end
    end
  end

  defmodule FakeLeg do
    @moduledoc false
    # The phone leg: linked to the bridge, which is its owner; every op the
    # bridge makes reaches the test, answered `:ok` unless scripted.
    use GenServer

    def start_link(opts) do
      case Keyword.get(opts, :refuse) do
        nil -> GenServer.start_link(__MODULE__, opts)
        reason -> {:error, reason}
      end
    end

    def dial(leg, dial), do: op(leg, {:dial, dial})
    def play(leg, frame), do: op(leg, {:play, frame})
    def clear(leg), do: op(leg, :clear)
    def press(leg, id, key), do: op(leg, {:press, id, key})
    def hangup(leg), do: op(leg, :hangup)

    defp op(leg, op), do: GenServer.call(leg, {:op, op})

    @impl true
    def init(opts) do
      Process.flag(:trap_exit, true)
      test = Keyword.fetch!(opts, :test)
      send(test, {:leg_started, self(), Keyword.drop(opts, [:test, :answers])})
      {:ok, %{test: test, answers: Keyword.get(opts, :answers, %{})}}
    end

    @impl true
    def handle_call({:op, op}, _from, state) do
      send(state.test, {:leg_op, self(), op})
      {:reply, Map.get(state.answers, kind(op), :ok), state}
    end

    defp kind(op) when is_atom(op), do: op
    defp kind(op), do: elem(op, 0)
  end

  defmodule FakeGuard do
    @moduledoc false
    def start({:watch_pid, os_pid}, opts) do
      test = Keyword.fetch!(opts, :test)
      send(test, {:guard_started, os_pid})

      # `Meetings.Caffeinate`'s answer for a helper already gone, or off macOS.
      if Keyword.get(opts, :inactive, false),
        do: :inactive,
        else: {:ok, %{test: test, os_pid: os_pid}}
    end

    def stop(%{test: test, os_pid: os_pid}) do
      send(test, {:guard_stopped, os_pid})
      :ok
    end
  end

  setup do
    registry = :"grok_session_test_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: registry})
    clock = :atomics.new(1, [])
    %{registry: registry, clock: clock, me: self()}
  end

  defp request do
    %{
      api_key: @api_key,
      model: "grok-voice-3.0",
      voice: "eve",
      instructions: @instructions,
      context: [],
      destination: "+12125550147",
      caller_number: "+16465550108",
      sip_username: "invented-connection-94",
      sip_password: @password,
      session_id: "phone_call_pc_0a1b2c3d4e5f",
      parent_session: "main-invented-94"
    }
  end

  # The words a Grok call runs on, as `Prompt` renders them for the certified
  # Grok profile from an invented brief, with that brief's block beside them.
  defp rendered do
    {:ok, brief} =
      Brief.new(
        %{
          "destination" => "+12125550147",
          "destination_kind" => "business",
          "number_source" => "The grill's own website.",
          "contact_name" => "Copperleaf Grill",
          "timezone" => "America/New_York",
          "goal" => "Ask whether a table for two is free at seven.",
          "completion_criteria" => ["The host says whether a table for two is free at seven."]
        },
        caller_number: "+16465550108",
        now: @now
      )

    {:ok, profile} = CarrierProfile.for_engine("xai_realtime")
    {:ok, rendered} = Prompt.render(brief, profile, now: @now)
    Map.put(rendered, :brief, BriefText.block(brief, @now))
  end

  defp rendered_request(rendered),
    do: %{request() | instructions: rendered.instructions, context: rendered.context}

  defp opts(ctx, creator, overrides) do
    test = ctx.me
    clock = ctx.clock

    Keyword.merge(
      [
        request: request(),
        caller: creator,
        registry: ctx.registry,
        url: "ws://127.0.0.1:1/v1/realtime?model=grok-voice-3.0",
        socket_opts: [egress: :invented_egress],
        server: %{host: "sip.example.net", port: 5061},
        stun: %{host: "stun.example.net", port: 3478},
        helper_path: "/invented/fermix-sip",
        client: {FakeXAI, [test: test]},
        leg: {FakeLeg, [test: test]},
        sleep_guard: {FakeGuard, [test: test]},
        schedule: fn message, ms ->
          send(test, {:scheduled, message, ms})
          make_ref()
        end,
        monotonic: fn -> :atomics.get(clock, 1) end
      ],
      overrides
    )
  end

  # The creator: a process of its own that asks the bridge to place the call
  # and tells the test the answer.
  defp creator do
    test = self()

    pid =
      spawn(fn ->
        receive do
          {:place, session} -> send(test, {:create_answer, Session.place(session, 3_600_000)})
        end
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp start!(ctx, overrides \\ []) do
    creator = creator()
    session = start_supervised!({Session, opts(ctx, creator, overrides)}, id: make_ref())
    ref = monitor!(session)
    send(creator, {:place, session})
    assert_receive {:socket_opened, socket, socket_opts}
    %{session: session, socket: socket, socket_opts: socket_opts, creator: creator, ref: ref}
  end

  # A monitor the bridge has taken in, before anything ends it.
  defp monitor!(pid) do
    ref = Process.monitor(pid)
    {:monitored_by, watchers} = Process.info(pid, :monitored_by)
    assert self() in watchers
    ref
  end

  defp deliver(call, frame) do
    {:ok, decoded} = XAIRealtimeClient.decode_server_event(frame)
    send(call.session, {:xai_realtime_event, call.socket, decoded})
  end

  defp sent!(type) do
    assert_receive {:xai_sent, %{"type" => ^type} = event}
    event
  end

  # Everything the bridge has sent the voice so far has reached the test: a
  # sync with the bridge, then a marker through the socket behind what it sent.
  defp voice_flushed!(call) do
    _state = :sys.get_state(call.session)
    send(call.socket, {:send, %{"type" => "test.flush"}})
    assert_receive {:xai_sent, %{"type" => "test.flush"}}
  end

  defp leg(call, event), do: send(call.session, {:phone_leg, call.leg, event})

  defp fire!(call, kind) do
    _state = :sys.get_state(call.session)
    assert_receive {:scheduled, {:phone_call_timer, ^kind, _token} = message, _ms}
    send(call.session, message)
  end

  defp advance_clock!(ctx, call, ms) do
    _state = :sys.get_state(call.session)
    :atomics.add(ctx.clock, 1, ms)
  end

  defp stopped!(call) do
    session = call.session
    assert_receive {:DOWN, _ref, :process, ^session, :normal}
  end

  # The voice opened and the call dialed, up to (not including) `trying`.
  defp dialing!(ctx, overrides \\ []) do
    call = start!(ctx, overrides)
    deliver(call, %{"type" => "session.created", "session" => %{"id" => "sess_invented_1"}})
    sent!("session.update")

    deliver(call, %{
      "type" => "session.updated",
      "session" => %{"turn_detection" => %{"type" => "server_vad"}}
    })

    assert_receive {:leg_started, leg, leg_opts}
    assert_receive {:leg_op, ^leg, {:dial, dial}}
    Map.merge(call, %{leg: leg, leg_opts: leg_opts, dial: dial})
  end

  # Placed: `trying` answered the create.
  defp placed!(ctx, overrides \\ []) do
    call = dialing!(ctx, overrides)
    leg(call, {:dialed, 4242})
    leg(call, {:trying, "invented-call-id-77"})

    assert_receive {:create_answer,
                    {:ok, %{session_id: id, carrier_call_id: "invented-call-id-77"}}}

    Map.put(call, :id, id)
  end

  # Placed, attached to the test as its worker, and answered.
  defp live!(ctx, overrides \\ []) do
    call = placed!(ctx, overrides)
    session = call.session
    :ok = Session.attach(session, self())
    assert_receive {:phone_call_transport, ^session, :attached}
    leg(call, :answered)
    assert_receive {:phone_call_transport, ^session, {:event, {:answered, _progress}}}
    call
  end

  defp event!(call) do
    session = call.session
    assert_receive {:phone_call_transport, ^session, {:event, event}}
    event
  end

  defp tick!(call, times \\ 1) do
    for _tick <- 1..times//1, do: leg(call, {:audio, @heard})
    _state = :sys.get_state(call.session)
    :ok
  end

  defp audio(response, item, bytes) do
    %{
      "type" => "response.output_audio.delta",
      "response_id" => response,
      "item_id" => item,
      "content_index" => 0,
      "delta" => Base.encode64(bytes)
    }
  end

  defp words(response, item, text) do
    %{
      "type" => "response.output_audio_transcript.delta",
      "response_id" => response,
      "item_id" => item,
      "delta" => text
    }
  end

  defp created(response, metadata \\ nil),
    do: %{"type" => "response.created", "response" => %{"id" => response, "metadata" => metadata}}

  defp done(response, status \\ "completed"),
    do: %{"type" => "response.done", "response" => %{"id" => response, "status" => status}}

  defp function_call(response, call_id, name, arguments) do
    %{
      "type" => "response.function_call_arguments.done",
      "response_id" => response,
      "item_id" => "item_#{call_id}",
      "call_id" => call_id,
      "name" => name,
      "arguments" => arguments
    }
  end

  defp transcript(item, text) do
    %{
      "type" => "conversation.item.input_audio_transcription.completed",
      "item_id" => item,
      "transcript" => text
    }
  end

  defp speech(kind, item), do: %{"type" => "input_audio_buffer.speech_#{kind}", "item_id" => item}

  describe "the voice first" do
    test "the socket opens asynchronously with the call's key, model and limits", ctx do
      call = start!(ctx)

      assert call.socket_opts[:url] == "ws://127.0.0.1:1/v1/realtime?model=grok-voice-3.0"
      assert call.socket_opts[:headers] == XAIRealtimeClient.headers(@api_key)
      assert call.socket_opts[:async] == true
      assert call.socket_opts[:egress] == :invented_egress
      assert call.socket_opts[:parent] == call.session
      assert_receive {:scheduled, {:phone_call_timer, :voice_open, _token}, 15_000}
    end

    test "configures the session on session.created, then dials once it is updated", ctx do
      call = start!(ctx)
      deliver(call, %{"type" => "session.created", "session" => %{"id" => "sess_invented_1"}})

      update = sent!("session.update")
      assert update == Jason.decode!(Jason.encode!(Voice.session_update(@instructions, "eve")))
      refute_received {:leg_started, _leg, _opts}

      deliver(call, %{
        "type" => "session.updated",
        "session" => %{"turn_detection" => %{"type" => "server_vad"}}
      })

      assert_receive {:leg_started, leg, leg_opts}
      assert leg_opts[:owner] == call.session
      assert leg_opts[:binary_path] == "/invented/fermix-sip"
      assert_receive {:leg_op, ^leg, {:dial, dial}}

      assert dial.server == %{host: "sip.example.net", port: 5061}
      assert dial.stun == %{host: "stun.example.net", port: 3478}
      assert dial.destination == "+12125550147"
      assert dial.caller_number == "+16465550108"
      assert dial.username == "invented-connection-94"
      assert dial.password == @password
      assert dial.max_call_ms == Limits.helper_call_limit_ms()
      assert_receive {:scheduled, {:phone_call_timer, :dial_report, _token}, 15_000}

      # The request, the password with it, is dropped once the dial is written.
      held = :erlang.term_to_binary(:sys.get_state(call.session).request)
      assert :binary.match(held, @password) == :nomatch
    end

    # xAI documents a session's instructions and no `system` conversation
    # item: the call's brief and how it opens end the instructions.
    test "the brief and how the call opens ride in the session's instructions, never in an item",
         ctx do
      rendered = rendered()
      call = start!(ctx, request: rendered_request(rendered))
      deliver(call, %{"type" => "session.created", "session" => %{"id" => "sess_invented_1"}})

      %{"session" => %{"instructions" => instructions}} = sent!("session.update")
      assert instructions =~ "\n\n" <> rendered.brief <> "\n\n"
      assert instructions =~ ~r/\n\nHow the call opens: [^\n]+\z/

      deliver(call, %{
        "type" => "session.updated",
        "session" => %{"turn_detection" => %{"type" => "server_vad"}}
      })

      assert_receive {:leg_started, leg, _leg_opts}
      assert_receive {:leg_op, ^leg, {:dial, _dial}}
      voice_flushed!(call)
      refute_received {:xai_sent, %{"type" => "conversation.item.create"}}
    end

    test "trying answers the create with a session id minted at random and the carrier's call id",
         ctx do
      first = placed!(ctx)
      assert "grok_" <> _random = first.id
      assert [{session, nil}] = Registry.lookup(ctx.registry, first.id)
      assert session == first.session
      refute first.id =~ "phone_call"
      refute first.id =~ "invented-call-id"

      second = placed!(ctx)
      refute second.id == first.id
    end

    test "from the dial on the Mac is kept awake for the helper, until the bridge ends", ctx do
      call = dialing!(ctx)
      leg(call, {:dialed, 4242})
      assert_receive {:guard_started, 4242}

      leg(call, {:trying, "invented-call-id-77"})
      assert_receive {:create_answer, {:ok, _created}}
      :ok = Session.attach(call.session, self())
      leg(call, {:down, :finished})
      stopped!(call)
      assert_receive {:guard_stopped, 4242}
    end
  end

  # A helper already gone when the guard is asked for it (a call refused at
  # once), or no Mac to keep awake: nothing is held, and nothing is stopped.
  test "a guard with nothing to hold leaves the call as it is", ctx do
    call = dialing!(ctx, sleep_guard: {FakeGuard, [test: self(), inactive: true]})
    leg(call, {:dialed, 4242})
    assert_receive {:guard_started, 4242}
    leg(call, {:trying, "invented-call-id-77"})
    assert_receive {:create_answer, {:ok, _created}}

    :ok = Session.attach(call.session, self())
    leg(call, {:down, :finished})
    stopped!(call)
    refute_received {:guard_stopped, _os_pid}
  end

  # Every failure before the dial answers with words that prove nothing was
  # dialed, and the bridge ends without starting a leg.
  describe "before the dial" do
    test "a refused upgrade is xAI's refusal in its words", ctx do
      call = start!(ctx)
      refused = %WebSockex.RequestError{code: 401, message: "Unauthorized"}
      send(call.session, {:EXIT, call.socket, {:error, refused}})

      assert_receive {:create_answer,
                      {:error, {:rejected, 401, %{message: "Unauthorized", code: nil, type: nil}}}}

      stopped!(call)
      refute_received {:leg_started, _leg, _opts}
    end

    test "a connect that never completed, or a socket gone before it was ready, is not sent",
         ctx do
      call = start!(ctx)
      error = %WebSockex.ConnError{original: :econnrefused}
      send(call.session, {:EXIT, call.socket, {:error, error}})
      assert_receive {:create_answer, {:error, {:not_sent, {:transport, :econnrefused}}}}
      stopped!(call)

      closed = start!(ctx)
      send(closed.session, {:EXIT, closed.socket, :normal})
      assert_receive {:create_answer, {:error, {:not_sent, {:voice_closed, :normal}}}}
      stopped!(closed)
      refute_received {:leg_started, _leg, _opts}
    end

    test "a vendor error before the session is ready is xAI's refusal, with no status", ctx do
      call = start!(ctx)
      deliver(call, %{"type" => "session.created", "session" => %{"id" => "sess_invented_1"}})

      deliver(call, %{
        "type" => "error",
        "error" => %{
          "type" => "invalid_request_error",
          "code" => "invalid_voice",
          "message" => "No such voice."
        }
      })

      assert_receive {:create_answer,
                      {:error,
                       {:rejected, nil,
                        %{
                          message: "No such voice.",
                          code: "invalid_voice",
                          type: "invalid_request_error"
                        }}}}

      stopped!(call)
      refute_received {:leg_started, _leg, _opts}
    end

    test "a voice session not open within its bound is not sent", ctx do
      call = start!(ctx)
      fire!(call, :voice_open)
      assert_receive {:create_answer, {:error, {:not_sent, :voice_session_timeout}}}
      stopped!(call)
      assert_receive {:xai_closed, _socket}
      refute_received {:leg_started, _leg, _opts}
    end

    test "a session configured with another turn detection is one it cannot run", ctx do
      call = start!(ctx)
      deliver(call, %{"type" => "session.created", "session" => %{"id" => "sess_invented_1"}})

      deliver(call, %{
        "type" => "session.updated",
        "session" => %{"turn_detection" => %{"type" => "none"}}
      })

      assert_receive {:create_answer, {:error, {:not_sent, :turn_detection_refused}}}
      stopped!(call)
      refute_received {:leg_started, _leg, _opts}
    end

    test "a socket the client refused to start is not sent", ctx do
      creator = creator()

      session =
        start_supervised!(
          {Session,
           opts(ctx, creator,
             client: {FakeXAI, [test: self(), refuse: :proxy_unsupported_transport]}
           )},
          id: make_ref()
        )

      ref = monitor!(session)
      send(creator, {:place, session})
      assert_receive {:create_answer, {:error, {:not_sent, :proxy_unsupported_transport}}}
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}
    end

    test "a helper this build lacks is not sent", ctx do
      call = start!(ctx, leg: {FakeLeg, [test: self(), refuse: :helper_missing]})
      deliver(call, %{"type" => "session.created", "session" => %{"id" => "sess_invented_1"}})
      deliver(call, %{"type" => "session.updated", "session" => %{}})
      assert_receive {:create_answer, {:error, {:not_sent, :helper_missing}}}
      stopped!(call)
    end
  end

  describe "the one dial" do
    test "a request that never left is not sent", ctx do
      call = dialing!(ctx)
      leg(call, {:dialed, 4242})

      leg(call, {:failed, %{sent: false, status: nil, reason: :unreachable, detail: "no answer"}})
      assert_receive {:create_answer, {:error, {:not_sent, {:carrier, :unreachable}}}}
      stopped!(call)
    end

    test "a leg gone before its dial was written placed nothing; after it, the call may exist",
         ctx do
      held = dialing!(ctx)
      leg(held, {:down, {:crashed, :no_hello}})

      assert_receive {:create_answer,
                      {:error, {:not_sent, {:phone_leg_down, {:crashed, :no_hello}}}}}

      stopped!(held)

      written = dialing!(ctx)
      leg(written, {:dialed, 4242})
      leg(written, {:down, {:crashed, {:exited, 1}}})

      assert_receive {:create_answer,
                      {:error, {:unknown, {:phone_leg_down, {:crashed, {:exited, 1}}}}}}

      stopped!(written)
    end

    test "a failure of a request that left, before trying, may have placed the call", ctx do
      call = dialing!(ctx)
      leg(call, {:dialed, 4242})
      leg(call, {:failed, %{sent: true, status: 403, reason: :rejected, detail: "Forbidden"}})
      assert_receive {:create_answer, {:error, {:unknown, {:carrier, :rejected}}}}
      stopped!(call)
    end

    test "no report within the dial's bound is unknown, and nothing is dialed again", ctx do
      call = dialing!(ctx)
      leg(call, {:dialed, 4242})
      fire!(call, :dial_report)
      assert_receive {:create_answer, {:error, {:unknown, :dial_report_timeout}}}
      stopped!(call)
      refute_received {:leg_op, _leg, {:dial, _dial}}
    end

    test "a dial the leg refuses names the field it refused, and is not sent", ctx do
      refusing = {FakeLeg, [test: self(), answers: %{dial: {:error, {:invalid, :password}}}]}
      call = dialing!(ctx, leg: refusing)

      assert_receive {:create_answer,
                      {:error, {:not_sent, {:dial_refused, {:invalid, :password}}}}}

      stopped!(call)
    end
  end

  describe "before the worker attaches" do
    test "what happens is held, and follows :attached in order; no audio before the answer",
         ctx do
      call = placed!(ctx)
      session = call.session
      assert_receive {:scheduled, {:phone_call_timer, :unattached, _token}, 10_000}

      leg(call, :ringing)
      leg(call, {:audio, @heard})
      leg(call, :answered)

      deliver(call, %{
        "type" => "error",
        "error" => %{"code" => "rate_limited", "message" => "Slow down."}
      })

      _state = :sys.get_state(session)
      refute_received {:phone_call_transport, ^session, _payload}
      refute_received {:xai_sent, %{"type" => "input_audio_buffer.append"}}

      :ok = Session.attach(session, self())
      assert_receive {:phone_call_transport, ^session, :attached}
      assert {:ringing, %{session_id: id, event_id: nil}} = event!(call)
      assert id == call.id
      assert {:answered, %{session_id: ^id}} = event!(call)

      assert {:vendor_error, %{code: "rate_limited", message: "Slow down.", client_event_id: nil}} =
               event!(call)
    end

    test "nobody attaching within the bound ends the bridge, and with it the leg", ctx do
      call = placed!(ctx)
      leg_ref = monitor!(call.leg)
      fire!(call, :unattached)
      stopped!(call)
      assert_receive {:DOWN, ^leg_ref, :process, _leg, _reason}
    end

    test "holding more than it may for a worker that never attaches ends the bridge", ctx do
      call = placed!(ctx)
      for _ringing <- 0..Limits.max_unattached_messages(), do: leg(call, :ringing)
      stopped!(call)
    end

    test "a call the leg ended before the attach is told whole once it attaches", ctx do
      call = placed!(ctx)
      session = call.session
      leg(call, {:failed, %{sent: true, status: 480, reason: :rejected, detail: "Unavailable"}})
      leg(call, {:down, :finished})
      _state = :sys.get_state(session)

      :ok = Session.attach(session, self())
      assert_receive {:phone_call_transport, ^session, :attached}
      assert {:call_failed, %{code: "480", message: "480 Unavailable"}} = event!(call)
      assert {:session_closed, %{reason: "call_failed"}} = event!(call)
      assert_receive {:phone_call_transport, ^session, {:closed, {:phone_leg, :finished}}}
      stopped!(call)
    end
  end

  describe "the creator" do
    test "dying before the voice opened ends the bridge, and nothing is dialed", ctx do
      call = start!(ctx)
      Process.exit(call.creator, :kill)
      stopped!(call)
      assert_receive {:xai_closed, _socket}
      refute_received {:leg_started, _leg, _opts}
    end

    test "dying while the call is dialed ends the bridge, and its leg with it", ctx do
      call = dialing!(ctx)
      leg_ref = monitor!(call.leg)
      Process.exit(call.creator, :kill)
      stopped!(call)
      assert_receive {:DOWN, ^leg_ref, :process, _leg, _reason}
    end
  end

  describe "the carrier's words, in the seam's" do
    test "a refusal proves no call: call_failed, then a confirmed close", ctx do
      call = live!(ctx)
      advance_clock!(ctx, call, 7_000)
      leg(call, {:failed, %{sent: true, status: 403, reason: :rejected, detail: "Forbidden D35"}})

      assert {:call_failed, %{code: "403", message: "403 Forbidden D35", param: nil}} =
               event!(call)

      assert {:session_closed, %{reason: "call_failed", seconds: 7.0, event_id: nil}} =
               event!(call)
    end

    test "a busy line or a declined call is its confirmed end alone, never a failure", ctx do
      for {status, word} <- [{486, "busy"}, {600, "busy"}, {603, "declined"}] do
        call = placed!(ctx)
        session = call.session
        :ok = Session.attach(session, self())
        assert_receive {:phone_call_transport, ^session, :attached}
        leg(call, :ringing)
        assert {:ringing, _progress} = event!(call)
        advance_clock!(ctx, call, 3_000)

        leg(
          call,
          {:failed, %{sent: true, status: status, reason: :rejected, detail: "Busy Here"}}
        )

        assert {:session_closed, %{reason: ^word, seconds: 3.0}} = event!(call)
        leg(call, {:down, :finished})
        assert_receive {:phone_call_transport, ^session, {:closed, {:phone_leg, :finished}}}
        refute_received {:phone_call_transport, ^session, {:event, {:call_failed, _failure}}}
        stopped!(call)
        :atomics.put(ctx.clock, 1, 0)
      end
    end

    # The failure is named in the seam's words and quotes nothing: the
    # helper's own description of it is no one's words.
    test "no final answer, or a lost connection, closes nothing: the end is unconfirmed", ctx do
      for {reason, word} <- [
            no_answer_from_carrier: "carrier_unanswered",
            connection_lost: "carrier_connection_lost"
          ] do
        call = live!(ctx)
        session = call.session

        leg(
          call,
          {:failed, %{sent: true, status: nil, reason: reason, detail: "the helper's own words"}}
        )

        assert {:call_failed, %{reason: ^word, code: nil, message: nil}} = event!(call)
        leg(call, {:down, :finished})
        assert_receive {:phone_call_transport, ^session, {:closed, {:phone_leg, :finished}}}
        refute_received {:phone_call_transport, ^session, {:event, {:session_closed, _closed}}}
        stopped!(call)
      end
    end

    test "an end the carrier confirmed closes the session under its word; one it did not, nothing",
         ctx do
      for {ended, word} <- [
            {%{by: :remote, acknowledged: true, duration_ms: 9_000}, "remote_hangup"},
            {%{by: :limit, acknowledged: true, duration_ms: 9_000}, "expired"},
            {%{by: :local, acknowledged: false, duration_ms: 9_000}, nil},
            {%{by: :limit, acknowledged: false, duration_ms: 9_000}, nil},
            {%{by: :connection_lost, acknowledged: false, duration_ms: 9_000}, nil}
          ] do
        call = live!(ctx)
        session = call.session
        leg(call, {:ended, ended})
        leg(call, {:down, :finished})

        if word do
          assert {:session_closed, %{reason: ^word}} = event!(call)
        end

        assert_receive {:phone_call_transport, ^session, {:closed, {:phone_leg, :finished}}}
        refute_received {:phone_call_transport, ^session, {:event, {:session_closed, _closed}}}
        stopped!(call)
      end
    end

    test "a helper that crashed closes with its reason, and confirms nothing", ctx do
      call = live!(ctx)
      session = call.session
      leg(call, {:down, {:crashed, {:exited, 2}}})

      assert_receive {:phone_call_transport, ^session,
                      {:closed, {:phone_leg, {:crashed, {:exited, 2}}}}}

      refute_received {:phone_call_transport, ^session, {:event, {:session_closed, _closed}}}
      stopped!(call)
    end

    test "a key: its id from the press, acknowledged or refused as the keypad matches", ctx do
      call = live!(ctx)
      assert {:ok, "k1"} = Session.press(call.session, "5")
      assert_receive {:leg_op, _leg, {:press, "k1", "5"}}
      leg(call, {:key_sent, "k1"})
      assert {:dtmf_sent, %{key: "5", client_event_id: "k1", event_id: nil}} = event!(call)

      assert {:ok, "k2"} = Session.press(call.session, "#")
      leg(call, {:key_failed, "k2", :not_negotiated})

      assert {:vendor_error,
              %{
                client_event_id: "k2",
                type: "key_failed:not_negotiated",
                code: nil,
                message: nil
              }} = event!(call)
    end

    test "a key the leg will not take is not sent, in the leg's words", ctx do
      call =
        live!(ctx, leg: {FakeLeg, [test: self(), answers: %{press: {:error, :not_answered}}]})

      assert {:error, {:not_sent, :not_answered}} = Session.press(call.session, "5")
    end
  end

  describe "what was said" do
    test "audio goes to the voice as the helper's clock ticks; the voice's words once heard",
         ctx do
      call = live!(ctx)
      tick!(call)
      assert %{"audio" => @heard} = sent!("input_audio_buffer.append")

      deliver(call, created("resp_1"))
      deliver(call, audio("resp_1", "item_a", :binary.copy(@said, 2)))
      deliver(call, words("resp_1", "item_a", "A table for two."))
      deliver(call, done("resp_1"))

      tick!(call, 2)
      assert_receive {:leg_op, _leg, {:play, first}}
      assert_receive {:leg_op, _leg, {:play, second}}
      assert Base.decode64!(first) == @said and Base.decode64!(second) == @said
      session = call.session
      refute_received {:phone_call_transport, ^session, {:event, {:transcript, _fragment}}}

      tick!(call)

      assert {:transcript,
              %{speaker: :assistant, text: "A table for two.", start_ms: ms, end_ms: ms}} =
               event!(call)

      # Answered, then four ticks.
      assert ms == 4 * 20
    end

    test "what the called party said comes before the voice's reply to it, even late", ctx do
      call = live!(ctx)
      tick!(call)
      deliver(call, speech(:started, "item_u"))
      assert {:remote_speech_started, %{event_id: nil}} = event!(call)
      tick!(call, 2)
      deliver(call, speech(:stopped, "item_u"))

      deliver(call, created("resp_2"))
      deliver(call, audio("resp_2", "item_b", @said))
      deliver(call, words("resp_2", "item_b", "Seven works."))
      deliver(call, done("resp_2"))
      tick!(call, 3)

      session = call.session
      refute_received {:phone_call_transport, ^session, {:event, {:transcript, _fragment}}}

      deliver(call, transcript("item_u", "Is seven free?"))

      assert {:transcript, %{speaker: :remote, text: "Is seven free?", start_ms: 20, end_ms: 60}} =
               event!(call)

      assert {:transcript, %{speaker: :assistant, text: "Seven works."}} = event!(call)
    end

    test "a transcription that never comes holds the voice's words only for its bound", ctx do
      call = live!(ctx)
      session = call.session
      deliver(call, speech(:started, "item_u"))
      assert {:remote_speech_started, %{event_id: nil}} = event!(call)
      deliver(call, speech(:stopped, "item_u"))
      deliver(call, words("resp_3", "item_c", "Hello?"))
      ticks = div(Limits.transcript_order_wait_ms(), 20)
      tick!(call, ticks - 1)
      refute_received {:phone_call_transport, ^session, {:event, {:transcript, _fragment}}}

      tick!(call)
      assert {:transcript, %{speaker: :assistant, text: "Hello?"}} = event!(call)

      deliver(call, transcript("item_u", "Hi."))
      assert {:transcript, %{speaker: :remote, text: "Hi."}} = event!(call)
    end

    # The called party began to speak: the worker hears that before any of
    # their words, once per utterance, and only on an answered call.
    test "the called party's speech start is reported once per utterance, carrying no words",
         ctx do
      call = live!(ctx)
      session = call.session
      tick!(call)
      deliver(call, speech(:started, "item_u"))
      assert {:remote_speech_started, %{event_id: nil}} = event!(call)

      deliver(call, speech(:started, "item_u"))
      deliver(call, speech(:stopped, "item_u"))
      _state = :sys.get_state(session)
      refute_received {:phone_call_transport, ^session, {:event, {:remote_speech_started, _}}}

      deliver(call, speech(:started, "item_v"))
      assert {:remote_speech_started, %{event_id: nil}} = event!(call)
    end

    test "no speech start is reported before the call is answered", ctx do
      call = placed!(ctx)
      session = call.session
      :ok = Session.attach(session, self())
      assert_receive {:phone_call_transport, ^session, :attached}
      deliver(call, speech(:started, "item_u"))
      _state = :sys.get_state(session)
      refute_received {:phone_call_transport, ^session, {:event, {:remote_speech_started, _}}}
    end

    # Held for a worker not yet attached, in order, as every event is.
    test "a speech start before the worker attaches is held behind the answer", ctx do
      call = placed!(ctx)
      session = call.session
      leg(call, :answered)
      deliver(call, speech(:started, "item_u"))
      _state = :sys.get_state(session)
      :ok = Session.attach(session, self())
      assert_receive {:phone_call_transport, ^session, :attached}
      assert {:answered, _progress} = event!(call)
      assert {:remote_speech_started, %{event_id: nil}} = event!(call)
    end

    test "a transcription of nothing is no words", ctx do
      call = live!(ctx)
      session = call.session
      deliver(call, speech(:started, "item_u"))
      deliver(call, speech(:stopped, "item_u"))
      deliver(call, transcript("item_u", "  "))
      _state = :sys.get_state(session)
      refute_received {:phone_call_transport, ^session, {:event, {:transcript, _fragment}}}
    end
  end

  describe "a barge-in" do
    test "drops what was not heard, fences the reply and says where the listener stopped", ctx do
      call = live!(ctx)
      session = call.session
      deliver(call, created("resp_1"))
      deliver(call, audio("resp_1", "item_a", :binary.copy(@said, 5)))
      deliver(call, words("resp_1", "item_a", "words never heard"))
      tick!(call)
      assert_receive {:leg_op, _leg, {:play, _frame}}

      deliver(call, speech(:started, "item_u"))
      assert_receive {:leg_op, _leg, :clear}

      assert %{"item_id" => "item_a", "content_index" => 0, "audio_end_ms" => 20} =
               sent!("conversation.item.truncate")

      # The fenced reply's later audio and words are dropped.
      deliver(call, audio("resp_1", "item_a", @said))
      deliver(call, words("resp_1", "item_a", "more never heard"))
      tick!(call, 3)
      refute_received {:leg_op, _leg, {:play, _frame}}
      refute_received {:phone_call_transport, ^session, {:event, {:transcript, _fragment}}}
    end

    test "over the goodbye, the voice's end_call is answered: the call goes on", ctx do
      call = live!(ctx)
      session = call.session
      deliver(call, created("resp_1"))
      deliver(call, audio("resp_1", "item_a", :binary.copy(@said, 3)))
      deliver(call, function_call("resp_1", "call_end_1", "end_call", ~s({"reason":"done"})))
      deliver(call, done("resp_1"))
      tick!(call)

      deliver(call, speech(:started, "item_u"))
      assert_receive {:leg_op, _leg, :clear}
      sent!("conversation.item.truncate")

      assert %{
               "item" => %{
                 "type" => "function_call_output",
                 "call_id" => "call_end_1",
                 "output" => output
               }
             } =
               sent!("conversation.item.create")

      assert output == Voice.call_goes_on()
      tick!(call, 5)
      refute_received {:phone_call_transport, ^session, {:event, {:finish, _finish}}}
    end
  end

  describe "functions" do
    test "ask_fermix is a delegation at once; its answer is the output, then one continuation",
         ctx do
      call = live!(ctx)
      deliver(call, created("resp_1"))
      deliver(call, function_call("resp_1", "call_ask_1", "ask_fermix", "{}"))

      assert {:delegation, %{id: "call_ask_1", target: "client", offset_ms: nil, event_id: nil}} =
               event!(call)

      deliver(call, done("resp_1"))
      assert {:ok, item_id} = Session.commentary(call.session, "call_ask_1", "The table is free.")

      assert %{
               "item" => %{
                 "id" => ^item_id,
                 "type" => "function_call_output",
                 "call_id" => "call_ask_1",
                 "output" => "The table is free."
               }
             } = sent!("conversation.item.create")

      assert %{"response" => %{"metadata" => %{"fermix_continuation" => _id}}} =
               sent!("response.create")

      assert {:error, {:not_sent, :not_pending}} =
               Session.commentary(call.session, "call_ask_1", "Again.")
    end

    test "a continuation not started is asked once more, then given up", ctx do
      call = live!(ctx)
      deliver(call, created("resp_1"))
      deliver(call, function_call("resp_1", "call_ask_1", "ask_fermix", "{}"))
      deliver(call, done("resp_1"))
      {:ok, _item} = Session.commentary(call.session, "call_ask_1", "The table is free.")
      sent!("response.create")

      wait = div(Limits.continuation_wait_ms(), 20)
      tick!(call, wait)
      sent!("response.create")
      tick!(call, wait)
      _state = :sys.get_state(call.session)
      refute_received {:xai_sent, %{"type" => "response.create"}}
    end

    test "end_call with each of the call's reasons is the finish, once the goodbye was heard",
         ctx do
      for reason <- ~w(done needs_owner cannot_proceed) do
        call = live!(ctx)
        deliver(call, created("resp_1"))
        deliver(call, audio("resp_1", "item_a", @said))
        deliver(call, function_call("resp_1", "call_end", "end_call", ~s({"reason":"#{reason}"})))
        deliver(call, done("resp_1"))
        tick!(call)
        assert_receive {:leg_op, _leg, {:play, _frame}}
        tick!(call)

        reason_atom = String.to_existing_atom(reason)
        assert {:finish, %{reason: ^reason_atom, event_id: nil}} = event!(call)
        refute_received {:xai_sent, %{"item" => %{"call_id" => "call_end"}}}
      end
    end

    test "end_call for voicemail is the finish at once, with nothing played first", ctx do
      call = live!(ctx)
      deliver(call, created("resp_1"))
      deliver(call, audio("resp_1", "item_a", :binary.copy(@said, 3)))
      deliver(call, function_call("resp_1", "call_vm", "end_call", ~s({"reason":"voicemail"})))
      assert_receive {:leg_op, _leg, :clear}

      tick!(call)
      assert {:finish, %{reason: :voicemail}} = event!(call)
      refute_received {:leg_op, _leg, {:play, _frame}}
    end

    test "a malformed call is answered with its refusal, never run", ctx do
      call = live!(ctx)
      session = call.session
      deliver(call, created("resp_1"))
      deliver(call, function_call("resp_1", "call_bad", "end_call", ~s({"reason":"later"})))

      assert %{"item" => %{"call_id" => "call_bad", "output" => output}} =
               sent!("conversation.item.create")

      assert output =~ "end_call takes one reason"
      deliver(call, function_call("resp_1", "call_other", "transfer", "{}"))
      assert %{"item" => %{"call_id" => "call_other"}} = sent!("conversation.item.create")
      tick!(call, 2)
      refute_received {:phone_call_transport, ^session, {:event, {:finish, _finish}}}
      refute_received {:phone_call_transport, ^session, {:event, {:delegation, _delegation}}}
    end

    # Talk to Fermix's greeting's way: the reply owed is asked for under the
    # session's instructions followed by the opening (xAI's per-response
    # instructions, which stand in for the session's for that reply alone).
    test "the opening, when nobody spoke, is the instructions of the one reply asked for", ctx do
      rendered = rendered()
      call = live!(ctx, request: rendered_request(rendered))
      assert {:ok, _id} = Session.commentary(call.session, nil, rendered.opening)

      assert %{
               "response" => %{
                 "instructions" => said,
                 "metadata" => %{"fermix_continuation" => _id}
               }
             } = sent!("response.create")

      assert said == rendered.instructions <> "\n\n" <> rendered.opening
      voice_flushed!(call)
      refute_received {:xai_sent, %{"type" => "conversation.item.create"}}
      refute_received {:xai_sent, %{"type" => "response.create"}}
    end

    # `GrokTurn` decides when the owed reply is due: never over a reply in
    # progress, and asked for once that reply is done.
    test "the opening waits out a reply in progress, and is asked for once it is done", ctx do
      rendered = rendered()
      call = live!(ctx, request: rendered_request(rendered))
      deliver(call, created("resp_own"))
      assert {:ok, _id} = Session.commentary(call.session, nil, rendered.opening)
      voice_flushed!(call)
      refute_received {:xai_sent, %{"type" => "response.create"}}
      refute_received {:xai_sent, %{"type" => "conversation.item.create"}}

      deliver(call, done("resp_own"))
      assert %{"response" => %{"instructions" => said}} = sent!("response.create")
      assert said == rendered.instructions <> "\n\n" <> rendered.opening
    end
  end

  describe "ends the bridge decides itself" do
    test "the voice lost mid-call hangs up, and the carrier's confirmed end says why", ctx do
      call = live!(ctx)
      session = call.session
      advance_clock!(ctx, call, 61_000)
      send(session, {:EXIT, call.socket, {:remote, :closed}})
      assert_receive {:leg_op, _leg, :hangup}

      leg(call, {:ended, %{by: :local, acknowledged: true, duration_ms: 61_000}})
      assert {:session_closed, %{reason: "voice_lost", seconds: 61.0}} = event!(call)
      leg(call, {:down, :finished})
      assert_receive {:phone_call_transport, ^session, {:closed, {:phone_leg, :finished}}}
      stopped!(call)
      refute_received {:socket_opened, _socket, _opts}
    end

    test "an answered call with no audio from the carrier hangs up as no_media", ctx do
      call = live!(ctx)
      leg(call, :no_media)
      assert_receive {:leg_op, _leg, :hangup}
      leg(call, {:ended, %{by: :local, acknowledged: true, duration_ms: 5_000}})
      assert {:session_closed, %{reason: "no_media"}} = event!(call)
    end

    test "a voice that outran the call's play queue hangs up as voice_overrun", ctx do
      call = live!(ctx)
      deliver(call, created("resp_1"))

      deliver(
        call,
        audio("resp_1", "item_a", :binary.copy(@said, Limits.max_play_queue_frames() + 1))
      )

      assert_receive {:leg_op, _leg, :hangup}
      leg(call, {:ended, %{by: :local, acknowledged: true, duration_ms: 5_000}})
      assert {:session_closed, %{reason: "voice_overrun"}} = event!(call)
    end

    test "the worker's hang-up answers at once, once; the first cause stands", ctx do
      call = live!(ctx)
      assert {:ok, :accepted} = Session.hangup(call.session)
      assert_receive {:leg_op, _leg, :hangup}
      assert {:ok, :accepted} = Session.hangup(call.session)
      leg(call, :no_media)
      _state = :sys.get_state(call.session)
      refute_received {:leg_op, _leg, :hangup}

      leg(call, {:ended, %{by: :local, acknowledged: true, duration_ms: 5_000}})
      assert {:session_closed, %{reason: "close_requested"}} = event!(call)
    end

    test "a worker that is gone ends the bridge, and its leg", ctx do
      call = placed!(ctx)
      leg_ref = monitor!(call.leg)
      worker = spawn(fn -> :ok end)
      :ok = Session.attach(call.session, worker)
      send(call.session, {:EXIT, worker, :killed})
      stopped!(call)
      assert_receive {:DOWN, ^leg_ref, :process, _leg, _reason}
    end

    test "close tells the worker, stop tells nobody; each ends the bridge at once", ctx do
      closed = live!(ctx)
      session = closed.session
      :ok = Session.close(session)
      assert_receive {:phone_call_transport, ^session, {:closed, :local_close}}
      stopped!(closed)

      stopped = live!(ctx)
      other = stopped.session
      :ok = Session.stop(other)
      stopped!(stopped)
      refute_received {:phone_call_transport, ^other, {:closed, _reason}}
    end
  end

  test "each finished response is one provider call, on the call's session", ctx do
    session_id = "phone_call_pc_#{System.unique_integer([:positive])}"
    TelemetryCapture.attach([[:fermix, :provider, :call]], session_id: session_id)
    call = live!(ctx, request: %{request() | session_id: session_id})

    deliver(call, created("resp_1"))
    advance_clock!(ctx, call, 1_200)

    deliver(call, %{
      "type" => "response.done",
      "response" => %{
        "id" => "resp_1",
        "status" => "completed",
        "usage" => %{"input_tokens" => 40, "output_tokens" => 12}
      }
    })

    assert_receive {:telemetry, [:fermix, :provider, :call], %{duration_ms: 1_200}, meta}
    assert meta.provider == :xai
    assert meta.model == "grok-voice-3.0"
    assert meta.agent == "phone_call_voice"
    assert meta.status == :ok
    assert meta.tokens == %{prompt: 40, completion: 12, total: 52}
    assert meta.parent_session == "main-invented-94"
  end

  describe "secrets" do
    test "neither the key nor the password reaches the worker, in any form", ctx do
      call = live!(ctx)
      quoted = "Bearer #{@api_key} for #{@password}; " <> Jason.encode!(%{"key" => @api_key})

      deliver(call, %{"type" => "error", "error" => %{"code" => "auth", "message" => quoted}})
      deliver(call, speech(:started, "item_u"))
      deliver(call, speech(:stopped, "item_u"))
      deliver(call, transcript("item_u", "my password is #{@password}"))

      leg(
        call,
        {:failed, %{sent: true, status: 401, reason: :unauthorized, detail: "auth #{@password}"}}
      )

      leg(call, {:down, {:helper_error, :internal, "lost #{@api_key}"}})
      stopped!(call)

      {:messages, messages} = Process.info(self(), :messages)
      printed = inspect(messages, limit: :infinity, printable_limit: :infinity)
      assert printed =~ "[REDACTED]"

      for form <- SecretScrub.forms([@api_key, @password]),
          do: refute(printed =~ form, form)
    end

    test "a refusal before the dial carries neither secret either", ctx do
      call = start!(ctx)
      deliver(call, %{"type" => "error", "error" => %{"message" => "bad key #{@api_key}"}})
      assert_receive {:create_answer, {:error, {:rejected, nil, %{message: message}}}}
      assert message == "bad key [REDACTED]"
    end

    test "a status or crash print holds no key, password, instructions, audio or words", ctx do
      call = live!(ctx)
      deliver(call, created("resp_1"))
      deliver(call, audio("resp_1", "item_a", :binary.copy(@said, 4)))
      deliver(call, words("resp_1", "item_a", "INVENTED-WORDS-SAID"))
      deliver(call, speech(:stopped, "item_u"))

      status =
        inspect(:sys.get_status(call.session), limit: :infinity, printable_limit: :infinity)

      state = inspect(:sys.get_state(call.session), limit: :infinity, printable_limit: :infinity)

      message =
        inspect(
          Session.format_status(%{
            state: :sys.get_state(call.session),
            message:
              {:xai_realtime_event, call.socket,
               {:user_transcript, "item_u", "INVENTED-WORDS-SAID"}},
            reason: {%RuntimeError{message: @password}, []}
          }),
          limit: :infinity,
          printable_limit: :infinity
        )

      for printed <- [status, state, message],
          secret <- [
            @api_key,
            @password,
            "INVENTED-INSTRUCTIONS",
            "INVENTED-WORDS-SAID",
            Base.encode64(@said)
          ] do
        refute printed =~ secret, secret
      end
    end
  end
end
