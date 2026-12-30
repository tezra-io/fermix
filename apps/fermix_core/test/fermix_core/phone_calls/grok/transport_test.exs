defmodule FermixCore.PhoneCalls.Grok.TransportTest do
  @moduledoc """
  Grok's transport over its real parts, with no network: the real
  `XAIRealtimeClient` against a WebSocket stand-in of xAI's realtime
  endpoint (`FermixTestSupport.XAIStandIn`: Bandit on 127.0.0.1, the way the
  GPT-Live wire tests stand in for OpenAI), the real `PhoneLeg` spawning a
  stand-in helper
  (`FermixTestSupport.FakeSipHelper`), the real bridge under a Grok subtree
  of the test's own, and the real worker (`PhoneCalls.Call`) over it all for
  whole calls and for the failure rows of M108 §08, each asserting the row's
  status, its stored words and its carrier call id. Only the backend turn,
  the outcome reader, the worker's timers and both monotonic clocks are
  fakes.

  async: false: the fakes report to a registered sink. The socket's two
  limits are handed in at the arrival bound. Every key, number and id is
  invented.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Meetings.Caffeinate
  alias FermixCore.Memory.Repo
  alias FermixCore.Net.Egress
  alias FermixCore.PhoneCalls.Brief
  alias FermixCore.PhoneCalls.Call
  alias FermixCore.PhoneCalls.CallControls
  alias FermixCore.PhoneCalls.CallTransport
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Grok
  alias FermixCore.PhoneCalls.Grok.Transport
  alias FermixCore.PhoneCalls.Ledger
  alias FermixCore.PhoneCalls.Limits
  alias FermixCore.PhoneCalls.Report
  alias FermixTestSupport.FakeSipHelper
  alias FermixTestSupport.PhoneCallFakes, as: Fakes
  alias FermixTestSupport.XAIStandIn

  @moduletag :tmp_dir
  @arrival_ms 10_000
  @t0 ~U[2031-03-04 15:00:00.000000Z]
  @credentials %{api_key: "sk-invented-phone-key", sip_password: "invented-trunk-secret"}

  setup ctx do
    Process.flag(:trap_exit, true)
    Fakes.register_sink!()
    start_supervised!(Fakes.script_spec())
    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-grok-wire-#{unique}.db")
    repo = :"grok_wire_repo_#{unique}"
    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path}, id: repo)
    registry = :"grok_wire_registry_#{unique}"
    start_supervised!({Registry, keys: :unique, name: registry})

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    names = %{
      supervisor: :"grok_wire_sup_#{unique}",
      registry: :"grok_wire_sessions_registry_#{unique}",
      sessions: :"grok_wire_sessions_#{unique}"
    }

    start_supervised!(Grok.Supervisor.child_spec(names))
    clock = :atomics.new(1, [])

    %{
      repo: repo,
      registry: registry,
      names: names,
      clock: clock,
      voice_clock: :atomics.new(1, []),
      helper: FakeSipHelper.write!(ctx.tmp_dir, Map.get(ctx, :helper, []))
    }
  end

  defp voice!(refuse \\ nil), do: XAIStandIn.start!(refuse: refuse)

  # The wiring a worker is handed: the stand-ins, the socket's limits at the
  # arrival bound, the test's subtree, the sleep guard where it has nothing
  # to hold, so no test keeps this Mac awake, and a schedule that arms
  # nothing, so no bound of the bridge's races a loaded runner (each is the
  # bridge's own tests' to fire).
  defp wiring(ctx, origin) do
    voice_clock = ctx.voice_clock

    [
      xai_ws_base_url: origin,
      egress: Egress.new([]),
      xai_connect_ms: @arrival_ms,
      xai_handshake_read_ms: @arrival_ms,
      carrier_address: %{host: "127.0.0.1", port: 15_061},
      carrier_roots_pem:
        "-----BEGIN CERTIFICATE-----\nMIIBinventedstandinroot\n-----END CERTIFICATE-----\n",
      stun_address: nil,
      sip_helper_path: ctx.helper.path,
      grok_names: ctx.names,
      grok_session: [
        sleep_guard: {Caffeinate, [os_type: {:unix, :linux}]},
        schedule: fn _message, _ms -> make_ref() end,
        monotonic: fn -> :atomics.get(voice_clock, 1) end
      ]
    ]
  end

  defp start!(ctx, origin) do
    {:ok, brief} =
      Brief.new(
        %{
          "destination" => "+12125550101",
          "destination_kind" => "business",
          "number_source" => "The bistro's own website.",
          "contact_name" => "Calloway Bistro",
          "timezone" => "America/New_York",
          "goal" => "Ask for a table for two on Saturday at 19:30.",
          "completion_criteria" => ["The host confirms a table for two at 19:30."]
        },
        caller_number: Fakes.caller(),
        now: @t0
      )

    attrs = %{
      request_id: "main-grok-#{System.unique_integer([:positive])}",
      owner_id: "default",
      authorization: "direct",
      origin_kind: "chat",
      delivery_mode: "origin",
      platform: "telegram",
      destination: "40017",
      mandate: Brief.to_map(brief),
      mandate_hash: Brief.hash(brief),
      model: "grok-voice-3.0",
      voice: "eve",
      prompt_version: "phone-test-1",
      carrier_profile: "telnyx_credential_grok_v1"
    }

    {:ok, {:admitted, row}} = Ledger.admit(attrs, @t0, server: ctx.repo)

    seams =
      ctx.clock
      |> Fakes.seams()
      |> Map.drop([:transport, :ledger])
      |> Map.put(:transport_opts, wiring(ctx, origin))

    args =
      Map.merge(seams, %{
        call_id: row.id,
        row: row,
        brief: brief,
        manager: self(),
        repo: ctx.repo,
        now_fn: fn -> @t0 end,
        session_id: "phone_call_" <> row.id,
        parent_session: row.request_id,
        registry: ctx.registry
      })

    {:ok, pid} = Call.start_link(args)
    %{pid: pid, id: row.id}
  end

  defp got!(type) do
    assert_receive {:voice_got, %{"type" => ^type} = event}, @arrival_ms
    event
  end

  defp fire!(call, kind) do
    _state = :sys.get_state(call.pid)
    assert_receive {:scheduled, {:phone_call_timer, ^kind, _token} = message, _ms}, @arrival_ms
    send(call.pid, message)
  end

  defp push(socket, events), do: send(socket, {:push, events})

  defp session!(ctx, call) do
    {:ok, row} = Ledger.get(call.id, server: ctx.repo)
    [{session, nil}] = Registry.lookup(ctx.names.registry, row.provider_session_id)
    session
  end

  # The voice opened, the call dialed and placed, the worker attached and the
  # call answered: the voice's socket and the bridge.
  defp answered!(ctx, call) do
    assert_receive {:voice_socket, socket}, @arrival_ms
    got!("session.update")
    attaching!()
    session = session!(ctx, call)
    FakeSipHelper.say!(ctx.helper, [~s({"event":"ringing"}), ~s({"event":"answered"})])
    assert_receive {:scheduled, {:phone_call_timer, :opening, _token}, _ms}, @arrival_ms
    %{socket: socket, session: session}
  end

  # The worker has its session id and has asked to attach.
  defp attaching!,
    do: assert_receive({:scheduled, {:phone_call_timer, :attach, _token}, _ms}, @arrival_ms)

  defp ended!(call) do
    pid = call.pid
    assert_receive {:phone_call_ended, id, report}, @arrival_ms
    assert id == call.id
    assert_receive {:EXIT, ^pid, :normal}, @arrival_ms
    report
  end

  defp row!(ctx, call) do
    {:ok, row} = Ledger.get(call.id, server: ctx.repo)
    row
  end

  # Ticks of the helper's clock, and a sync with the bridge once it has
  # appended the last of them to the voice.
  defp tick!(ctx, count) do
    FakeSipHelper.say!(ctx.helper, FakeSipHelper.ticks(count))
    for _tick <- 1..count//1, do: got!("input_audio_buffer.append")
    :ok
  end

  test "one whole call: voice, dial, ring, answer, a delegation, a key, the voice's goodbye, the end",
       ctx do
    origin = voice!()
    call = start!(ctx, origin)

    # The voice first: its socket carries the call's key and model.
    assert_receive {:voice_upgrade, "model=grok-voice-3.0", headers}, @arrival_ms
    assert {"authorization", "Bearer sk-invented-phone-key"} in headers
    %{socket: socket, session: session} = answered!(ctx, call)

    # One dial, as the helper read it.
    assert [%{"op" => "dial"} = dial] = FakeSipHelper.ops(ctx.helper)
    assert dial["server"]["host"] == "127.0.0.1"
    assert dial["destination"] == "+12125550101"
    assert dial["caller_number"] == Fakes.caller()
    assert dial["username"] == "fermixtrunk01"
    assert dial["password"] == "invented-trunk-secret"
    refute Map.has_key?(dial, "stun")

    row = row!(ctx, call)
    assert row.carrier_call_id == "invented-call-id-1"
    assert "grok_" <> _random = row.provider_session_id

    # The called party speaks first, and the voice delegates.
    tick!(ctx, 2)

    push(socket, [
      %{"type" => "input_audio_buffer.speech_started", "item_id" => "item_u1"},
      %{"type" => "input_audio_buffer.speech_stopped", "item_id" => "item_u1"},
      %{
        "type" => "conversation.item.input_audio_transcription.completed",
        "item_id" => "item_u1",
        "transcript" => "Calloway Bistro, how can I help?"
      },
      %{"type" => "response.created", "response" => %{"id" => "resp_1", "metadata" => nil}},
      %{
        "type" => "response.function_call_arguments.done",
        "response_id" => "resp_1",
        "item_id" => "item_f1",
        "call_id" => "call_ask_1",
        "name" => "ask_fermix",
        "arguments" => "{}"
      },
      %{"type" => "response.done", "response" => %{"id" => "resp_1", "status" => "completed"}}
    ])

    fire!(call, {:settle, "call_ask_1"})
    assert_receive {:delegate_run, request}, @arrival_ms
    assert [%{speaker: :remote, text: "Calloway Bistro, how can I help?"}] = request.window

    # A key from the turn, sent by the phone and acknowledged.
    press =
      Task.async(fn ->
        CallControls.press_keys(call.id, request.handle, "1", registry: ctx.registry)
      end)

    assert {:ok, %{confirmed: "1", unconfirmed: "", stopped: nil}} =
             Task.await(press, @arrival_ms)

    # The turn's answer becomes the function's output, and the voice is asked to go on.
    send(
      call.pid,
      {:phone_call_delegation, call.id, "call_ask_1",
       {:ok, %{reply: "A table at 19:30 is free.", backend_usage: %{"total_tokens" => 640}}}}
    )

    assert %{"item" => %{"type" => "function_call_output", "call_id" => "call_ask_1"}} =
             got!("conversation.item.create")

    got!("response.create")

    # The voice says goodbye and ends the call; the worker hangs up once it was heard.
    push(socket, [
      %{"type" => "response.created", "response" => %{"id" => "resp_2", "metadata" => nil}},
      %{
        "type" => "response.output_audio.delta",
        "response_id" => "resp_2",
        "item_id" => "item_a2",
        "content_index" => 0,
        "delta" => Base.encode64(:binary.copy(<<0x22>>, 320))
      },
      %{
        "type" => "response.output_audio_transcript.delta",
        "response_id" => "resp_2",
        "item_id" => "item_a2",
        "delta" => "Thank you, goodbye."
      },
      %{
        "type" => "response.function_call_arguments.done",
        "response_id" => "resp_2",
        "item_id" => "item_f2",
        "call_id" => "call_end_1",
        "name" => "end_call",
        "arguments" => ~s({"reason":"done"})
      },
      %{"type" => "response.done", "response" => %{"id" => "resp_2", "status" => "completed"}}
    ])

    _state = :sys.get_state(session)
    :atomics.add(ctx.voice_clock, 1, 61_000)
    tick!(ctx, 3)

    report = ended!(call)
    assert report.status == "ended"
    assert report.voice_seconds == 61
    assert report.usage_state == "voice_duration_confirmed"
    assert report.failure_reason == nil

    ops = FakeSipHelper.ops(ctx.helper)

    assert ops |> Enum.map(& &1["op"]) |> Enum.reject(&(&1 == "audio")) == [
             "dial",
             "key",
             "hangup"
           ]

    assert length(for(%{"op" => "audio"} <- ops, do: 1)) == 2

    row = row!(ctx, call)
    assert row.closure_reason == "close_requested"
    assert row.dtmf_keys == 1
    assert row.carrier_call_id == "invented-call-id-1"
  end

  # xAI documents a session's instructions and a reply's own, and no `system`
  # conversation item: the worker's brief and how the call opens end the
  # session's instructions, and its opening, on a line nobody spoke on, is the
  # instructions of the one reply that says it, after the session's own.
  test "the brief rides in the session's instructions and the opening in its reply's, never an item",
       ctx do
    call = start!(ctx, voice!())
    assert_receive {:voice_socket, _socket}, @arrival_ms
    %{"session" => %{"instructions" => instructions}} = got!("session.update")
    assert instructions =~ ~s(\nObjective: "Ask for a table for two on Saturday at 19:30."\n)
    assert instructions =~ ~r/\n\nHow the call opens: [^\n]+\z/
    attaching!()
    FakeSipHelper.say!(ctx.helper, [~s({"event":"ringing"}), ~s({"event":"answered"})])
    assert_receive {:scheduled, {:phone_call_timer, :opening, _token} = opening, _ms}, @arrival_ms

    # Nobody spoke within the opening's wait.
    send(call.pid, opening)
    %{"response" => %{"instructions" => said}} = got!("response.create")
    assert said == instructions <> "\n\n" <> :sys.get_state(call.pid).opening
    refute_received {:voice_got, %{"type" => "conversation.item.create"}}

    # The voice it asked to speak has had its time: the deadline hangs up at once.
    Fakes.advance_clock!(ctx.clock, call.pid, Limits.speech_quiet_ms())
    fire!(call, :deadline)
    assert ended!(call).failure_reason == "call_deadline_reached"
  end

  # The called party opens the call and speaks for longer than the opening's
  # wait. xAI transcribes them only once they stop, but the bridge reports
  # their speech start, so the worker hears them from it: the voice's own
  # opening is never sent over them, and the one opening is theirs.
  test "a greeting longer than the opening's wait is the call's one opening", ctx do
    call = start!(ctx, voice!())
    assert_receive {:voice_socket, socket}, @arrival_ms
    got!("session.update")
    attaching!()
    FakeSipHelper.say!(ctx.helper, [~s({"event":"ringing"}), ~s({"event":"answered"})])
    assert_receive {:scheduled, {:phone_call_timer, :silence, _token}, _ms}, @arrival_ms
    assert_receive {:scheduled, {:phone_call_timer, :opening, _token} = opening, _ms}, @arrival_ms

    tick!(ctx, 2)
    push(socket, [%{"type" => "input_audio_buffer.speech_started", "item_id" => "item_u1"}])
    # The worker heard them begin: their silence timer is armed again.
    assert_receive {:scheduled, {:phone_call_timer, :silence, _token}, _ms}, @arrival_ms

    # The opening's wait passes while they still speak, and they speak on.
    send(call.pid, opening)
    tick!(ctx, 5)

    push(socket, [
      %{"type" => "input_audio_buffer.speech_stopped", "item_id" => "item_u1"},
      %{
        "type" => "conversation.item.input_audio_transcription.completed",
        "item_id" => "item_u1",
        "transcript" => "Calloway Bistro, good evening, this is Dana, how can I help you?"
      }
    ])

    assert_receive {:scheduled, {:phone_call_timer, :silence, _token}, _ms}, @arrival_ms
    state = :sys.get_state(call.pid)
    refute state.opening_sent?

    assert [%{speaker: :remote, text: "Calloway Bistro, good evening" <> _rest}] =
             state.transcript

    refute_received {:voice_got, %{"type" => "conversation.item.create"}}

    fire!(call, :deadline)
    assert ended!(call).failure_reason == "call_deadline_reached"
  end

  describe "the failure rows (M108 §08)" do
    test "xAI refuses the key: failed, nothing dialed, in xAI's words", ctx do
      call = start!(ctx, voice!(401))
      report = ended!(call)

      assert report.status == "failed"
      assert report.failure_reason == "create_rejected: HTTP 401"
      assert report.vendor_message == "Unauthorized"
      assert report.voice_seconds == 0
      row = row!(ctx, call)
      assert row.carrier_call_id == nil
      assert FakeSipHelper.ops(ctx.helper) == []
    end

    test "Telnyx refuses the call: failed, in Telnyx's own words, with its code", ctx do
      call = start!(ctx, voice!())
      assert_receive {:voice_socket, _socket}, @arrival_ms
      attaching!()

      FakeSipHelper.say!(ctx.helper, [
        ~s({"event":"failed","sent":true,"status":403,"reason":"rejected","detail":"Caller Origination Number is Invalid D35"})
      ])

      report = ended!(call)
      assert report.status == "failed"
      assert report.failure_reason == "call_failed"
      assert report.vendor_message == "403 Caller Origination Number is Invalid D35"
      row = row!(ctx, call)
      assert row.closure_reason == "call_failed"
      assert row.carrier_call_id == "invented-call-id-1"
    end

    @tag helper: [duration_ms: 0]
    test "nobody answers within a minute: ended, the call withdrawn", ctx do
      call = start!(ctx, voice!())
      assert_receive {:voice_socket, _socket}, @arrival_ms
      attaching!()
      FakeSipHelper.say!(ctx.helper, [~s({"event":"ringing"})])
      fire!(call, :ringing)

      report = ended!(call)
      assert report.status == "ended"
      assert report.failure_reason == "no_answer"
      assert List.last(FakeSipHelper.ops(ctx.helper))["op"] == "hangup"
      assert row!(ctx, call).carrier_call_id == "invented-call-id-1"
    end

    # Busy or declined: ended, nothing agreed, as a call nobody answered is,
    # each in its own words, and with no carrier words kept, as there are
    # none for a call nobody answered.
    for {status, closure, word} <- [
          {486, "busy", "line_busy"},
          {603, "declined", "call_declined"}
        ] do
      @tag busy: {status, closure, word}
      test "#{closure}: ended, nothing agreed, in words of its own", ctx do
        {status, closure, word} = ctx.busy
        call = start!(ctx, voice!())
        assert_receive {:voice_socket, _socket}, @arrival_ms
        attaching!()

        failed = %{
          "event" => "failed",
          "sent" => true,
          "status" => status,
          "reason" => "rejected",
          "detail" => "Busy Here"
        }

        FakeSipHelper.say!(ctx.helper, [~s({"event":"ringing"}), Jason.encode!(failed)])

        # The reading is handed what a call nobody answered hands it, so the
        # outcome reads as one (`Outcome.extract/4`: not answered).
        assert_receive {:extract, [], %{answered: false, end_reason: :no_answer}, _opts},
                       @arrival_ms

        report = ended!(call)
        assert report.status == "ended"
        assert report.failure_reason == word
        assert report.outcome == "unknown"
        assert report.vendor_message == nil
        assert report.usage_state == "voice_duration_confirmed"

        row = row!(ctx, call)
        assert row.closure_reason == closure
        assert row.carrier_call_id == "invented-call-id-1"
        assert Enum.count(FakeSipHelper.ops(ctx.helper), &(&1["op"] == "dial")) == 1
        grok = CarrierProfile.fetch!("telnyx_credential_grok_v1")
        assert Report.reason_sentence(grok, word) in Report.sentences()
      end
    end

    # A failure the helper found itself, with no status from Telnyx: its own
    # failure word, nothing quoted, and its end unconfirmed, since Telnyx
    # never said the call is gone.
    for {reason, word, detail} <- [
          {"connection_lost", "carrier_connection_lost", "the connection dropped"},
          {"no_answer_from_carrier", "carrier_unanswered", "no final answer within 32 s"},
          {"srtp_not_agreed", "encryption_not_agreed", "the answer offers no SRTP"},
          {"media_not_agreed", "audio_not_agreed", "the answer offers no PCMU audio"}
        ] do
      @found {reason, word, detail}
      test "#{reason} after the request left: #{word}, nothing quoted, its end unconfirmed",
           ctx do
        {reason, word, detail} = @found
        call = start!(ctx, voice!())
        assert_receive {:voice_socket, _socket}, @arrival_ms
        attaching!()

        failed = %{
          "event" => "failed",
          "sent" => true,
          "status" => nil,
          "reason" => reason,
          "detail" => detail
        }

        FakeSipHelper.say!(ctx.helper, [Jason.encode!(failed)])

        report = ended!(call)
        assert report.status == "closure_unconfirmed"
        assert report.failure_reason == word
        assert report.vendor_message == nil
        row = row!(ctx, call)
        assert row.carrier_call_id == "invented-call-id-1"
        assert Enum.count(FakeSipHelper.ops(ctx.helper), &(&1["op"] == "dial")) == 1

        grok = CarrierProfile.fetch!("telnyx_credential_grok_v1")
        sentence = Report.reason_sentence(grok, word)
        assert sentence in Report.sentences()
        refute sentence == Report.reason_sentence(grok, "flux_capacitor")
      end
    end

    test "answered, and no audio arrives: ended by Fermix, with that reason", ctx do
      call = start!(ctx, voice!())
      _call = answered!(ctx, call)
      FakeSipHelper.say!(ctx.helper, [~s({"event":"no_media"})])

      report = ended!(call)
      assert report.status == "ended"
      assert report.failure_reason == "no_call_audio"
      assert row!(ctx, call).closure_reason == "no_media"
    end

    test "the voice connection drops mid-call: ended by Fermix, with that reason", ctx do
      call = start!(ctx, voice!())
      %{socket: socket} = answered!(ctx, call)
      send(socket, :drop)

      report = ended!(call)
      assert report.status == "ended"
      assert report.failure_reason == "voice_connection_lost"
      assert row!(ctx, call).closure_reason == "voice_lost"
    end

    @tag helper: [
           on_hangup: [~s({"event":"ended","by":"local","acknowledged":false,"duration_ms":4000})]
         ]
    test "Fermix hangs up and Telnyx never acknowledges: termination unconfirmed", ctx do
      call = start!(ctx, voice!())
      _call = answered!(ctx, call)
      fire!(call, :deadline)

      report = ended!(call)
      assert report.status == "closure_unconfirmed"
      assert report.failure_reason == "call_deadline_reached"
      assert row!(ctx, call).carrier_call_id == "invented-call-id-1"
    end

    # The bridge takes Fermix's hang-up and the carrier never acts on it: the
    # hang-up is not asked again, and the bridge, its leg with it, ends at
    # the drain's end.
    @tag helper: [on_hangup: {:keep_reading, []}]
    test "a hang-up taken and the call never closing: asked once, the bridge ended at the drain",
         ctx do
      call = start!(ctx, voice!())
      %{session: session} = answered!(ctx, call)
      ref = Process.monitor(session)
      fire!(call, :deadline)
      fire!(call, :drain)

      assert ended!(call).status == "closure_unconfirmed"
      assert_receive {:DOWN, ^ref, :process, ^session, _reason}, @arrival_ms
      await_file!(FakeSipHelper.eof_path(ctx.helper))
      assert Enum.count(FakeSipHelper.ops(ctx.helper), &(&1["op"] == "hangup")) == 1
      refute_received {:scheduled, {:phone_call_timer, :hangup_resend, _token}, _ms}
      assert row!(ctx, call).cleanup_attempts == 1
    end

    # Every hang-up the session may get already counted: the worker sends none,
    # and the bridge, its leg with it, ends at the drain's end all the same.
    test "the session's hang-ups spent: none sent, the bridge ended at the drain", ctx do
      call = start!(ctx, voice!())
      %{session: session} = answered!(ctx, call)

      for _counted <- 1..Limits.max_hangup_requests(),
          do: {:ok, _row} = Ledger.consume(call.id, :cleanup_attempts, server: ctx.repo)

      ref = Process.monitor(session)

      capture_log(fn ->
        fire!(call, :deadline)
        fire!(call, :drain)
        assert ended!(call).status == "closure_unconfirmed"
      end)

      assert_receive {:DOWN, ^ref, :process, ^session, _reason}, @arrival_ms
      await_file!(FakeSipHelper.eof_path(ctx.helper))
      refute Enum.any?(FakeSipHelper.ops(ctx.helper), &(&1["op"] == "hangup"))
    end

    test "the worker gone: the bridge ends, and the helper hangs up on its stdin's end", ctx do
      call = start!(ctx, voice!())
      %{session: session} = answered!(ctx, call)
      ref = Process.monitor(session)
      Process.unlink(call.pid)
      Process.exit(call.pid, :kill)

      assert_receive {:DOWN, ^ref, :process, ^session, _reason}, @arrival_ms
      await_file!(FakeSipHelper.eof_path(ctx.helper))
    end
  end

  describe "the transport's own answers" do
    test "a request no call could carry is refused before anything starts", ctx do
      base = %{
        api_key: "sk-invented-phone-key",
        model: "grok-voice-3.0",
        voice: "eve",
        instructions: "Ask about a table.",
        context: [],
        destination: "+12125550101",
        caller_number: Fakes.caller(),
        sip_username: "fermixtrunk01",
        sip_password: "invented-trunk-secret",
        session_id: "phone_call_pc_000000000001",
        parent_session: nil
      }

      opts = wiring(ctx, "ws://127.0.0.1:1")

      for {field, value} <- [
            api_key: "sk-invented\nkey",
            destination: "2125550101",
            caller_number: "+0",
            instructions: " ",
            # A Grok call's brief rides in its instructions: no item carries a context.
            context: ["Call brief. Objective: \"Ask about a table.\""],
            sip_password: String.duplicate("p", 4_097)
          ] do
        assert {:error, {:not_sent, {:invalid, ^field}}} =
                 Transport.create_session(Map.put(base, field, value), opts)
      end

      assert DynamicSupervisor.which_children(ctx.names.sessions) == []
    end

    test "a route the network proxy would carry is refused, the voice's and the carrier's", ctx do
      proxied = Egress.new(proxy: "http://proxy.test:3128")
      opts = wiring(ctx, "wss://api.x.ai") |> Keyword.put(:egress, proxied)

      assert Transport.route(opts) == {:error, {:not_sent, :proxy_unsupported_transport}}
      assert Transport.route(Keyword.put(opts, :egress, Egress.new([]))) == :ok

      # Only the carrier's signalling would go through the proxy: still refused.
      bypass_voice = Egress.new(proxy: "http://proxy.test:3128", proxy_bypass: ["api.x.ai"])
      vendor = Keyword.drop(opts, [:carrier_address, :egress]) ++ [egress: bypass_voice]
      assert Transport.route(vendor) == {:error, {:not_sent, :proxy_unsupported_transport}}
    end

    # Readiness's question (`CallTransport.phone_helper?/1`): the plan the
    # bridge's leg makes, over the wiring's helper.
    test "the phone helper is there where the leg could start it, and missing otherwise", ctx do
      assert Transport.phone_helper?(wiring(ctx, "ws://127.0.0.1:1"))
      refute Transport.phone_helper?(sip_helper_path: Path.join(ctx.tmp_dir, "no-fermix-sip"))
    end

    test "a session that is gone has nothing to end, and cannot be attached", ctx do
      opts = wiring(ctx, "ws://127.0.0.1:1")

      assert Transport.hangup("grok_gone", @credentials, opts) ==
               {:ok, {:already_ended, nil, %{message: nil, code: nil, type: nil}}}

      assert Transport.cleanup_hangup("grok_gone", opts) == :ok
      assert Transport.attach("grok_gone", @credentials, opts) == {:error, :session_ended}

      row = %{carrier_profile: "telnyx_credential_grok_v1", provider_session_id: "grok_gone"}
      assert CallTransport.cleanup_hangup(row, opts) == :ok
    end

    test "names its subtree for the phone-call subtree to start", ctx do
      assert [%{id: id, type: :supervisor}] = Transport.children(grok_names: ctx.names)
      assert id == ctx.names.supervisor
      assert [_spec] = CallTransport.children(grok_names: ctx.names)
    end
  end

  # `kill -0`-free: the fake writes the file as its stdin ends.
  defp await_file!(path, attempts \\ div(@arrival_ms, 20)) do
    cond do
      File.exists?(path) ->
        :ok

      attempts == 0 ->
        flunk("#{Path.basename(path)} never appeared")

      true ->
        # sleep: polls a file the fake writes, which tells no process
        Process.sleep(20)
        await_file!(path, attempts - 1)
    end
  end
end
