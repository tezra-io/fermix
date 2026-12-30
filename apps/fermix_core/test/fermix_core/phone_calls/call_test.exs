defmodule FermixCore.PhoneCalls.CallTest do
  # async: false: the fakes report to a registered sink and read a registered
  # script (`FermixTestSupport.PhoneCallFakes`). The Repo, the registry and
  # every clock are the test's own; every timer expiry is delivered by hand,
  # and nothing here can reach a network, a carrier or a model.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Memory.Repo
  alias FermixCore.PhoneCalls.Brief
  alias FermixCore.PhoneCalls.Call
  alias FermixCore.PhoneCalls.CallControls
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Config
  alias FermixCore.PhoneCalls.Ledger
  alias FermixCore.PhoneCalls.Limits
  alias FermixCore.PhoneCalls.OpenAILive
  alias FermixCore.PhoneCalls.Outcome
  alias FermixCore.PhoneCalls.Readiness
  alias FermixTestSupport.PhoneCallFakes, as: Fakes

  # Every name, number and id here is invented.
  @t0 ~U[2031-03-04 15:00:00.000000Z]
  @session "sess_invented_1"

  defmodule PromptTooLarge do
    def render(_brief, _profile, _opts), do: {:error, {:prompt_too_large, :input, 40_000, 24_576}}
  end

  setup do
    Process.flag(:trap_exit, true)
    Fakes.register_sink!()
    start_supervised!(Fakes.script_spec())
    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-phone-call-#{unique}.db")
    repo = :"phone_call_repo_#{unique}"
    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path}, id: repo)
    registry = :"phone_call_registry_#{unique}"
    start_supervised!({Registry, keys: :unique, name: registry})

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    %{repo: repo, registry: registry, clock: :atomics.new(1, [])}
  end

  # --- fixtures ------------------------------------------------------------------

  defp brief! do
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

    brief
  end

  defp admit!(ctx, brief, voice, profile \\ CarrierProfile.default()) do
    attrs = %{
      request_id: "main-#{System.unique_integer([:positive])}",
      owner_id: "default",
      authorization: "direct",
      origin_kind: "chat",
      delivery_mode: "origin",
      platform: "telegram",
      destination: "40017",
      mandate: Brief.to_map(brief),
      mandate_hash: Brief.hash(brief),
      model: profile.model,
      voice: voice,
      prompt_version: "phone-test-1",
      carrier_profile: profile.id
    }

    {:ok, {:admitted, row}} = Ledger.admit(attrs, @t0, server: ctx.repo)
    row
  end

  # Starts a worker linked to this test, which stands in for the Manager.
  # `:row_voice` in `overrides` is the voice the row was admitted with, and
  # `:row_profile` its profile.
  defp start!(ctx, overrides \\ %{}, prepare \\ fn _id -> :ok end) do
    brief = brief!()
    {voice, overrides} = Map.pop(overrides, :row_voice, "marin")
    {profile, overrides} = Map.pop(overrides, :row_profile, CarrierProfile.default())
    row = admit!(ctx, brief, voice, profile)
    prepare.(row.id)

    args =
      %{
        call_id: row.id,
        row: row,
        brief: brief,
        manager: self(),
        repo: ctx.repo,
        now_fn: fn -> @t0 end,
        session_id: "phone_call_" <> row.id,
        parent_session: row.request_id,
        registry: ctx.registry
      }
      |> Map.merge(Fakes.seams(ctx.clock))
      |> Map.merge(overrides)

    {:ok, pid} = Call.start_link(args)
    %{pid: pid, id: row.id, brief: brief}
  end

  defp create! do
    assert_receive {:create, task, request}
    {task, request}
  end

  defp created!(call, session \\ @session) do
    {task, request} = create!()
    Fakes.answer(task, {:ok, %{session_id: session, http_status: 201, transport_type: "sip"}})
    assert_receive {:attach, sideband, ^session, "sk-invented-phone-key"}
    Map.merge(call, %{sideband: sideband, session: session, request: request})
  end

  defp attached!(call) do
    sideband!(call, :attached)
    call
  end

  # Answered, and nobody spoke within the opening's wait: the opening is said.
  defp live!(ctx, overrides \\ %{}, prepare \\ fn _id -> :ok end) do
    call = ctx |> start!(overrides, prepare) |> created!() |> attached!()
    event!(call, {:answered, %{session_id: @session, event_id: "evt_answered"}})
    fire!(call, :opening)
    assert_receive {:said, nil, _opening}
    call
  end

  defp sideband!(call, payload),
    do: send(call.pid, {:phone_call_transport, call.sideband, payload})

  defp event!(call, event), do: sideband!(call, {:event, event})

  defp said!(call, speaker, text, start_ms \\ nil, end_ms \\ nil) do
    event!(
      call,
      {:transcript,
       %{speaker: speaker, text: text, start_ms: start_ms, end_ms: end_ms, event_id: nil}}
    )
  end

  defp closed!(call, seconds, reason \\ "close_requested") do
    event!(call, {:session_closed, %{reason: reason, seconds: seconds, event_id: "evt_closed"}})
  end

  defp usage!(call, seconds) do
    event!(
      call,
      {:usage, %{seconds: seconds, cumulative: true, context_usage_ratio: nil, event_id: nil}}
    )
  end

  defp delegation!(call, id, target \\ "client") do
    event!(call, {:delegation, %{id: id, target: target, offset_ms: 4_000, event_id: nil}})
  end

  # A delegation that runs its turn; answers the request the delegate got.
  defp running!(call, id) do
    delegation!(call, id)
    fire!(call, {:settle, id})
    assert_receive {:delegate_run, %{delegation_id: ^id} = request}
    request
  end

  defp answer!(call, request, reply, usage \\ nil) do
    send(
      call.pid,
      {:phone_call_delegation, call.id, request.delegation_id,
       {:ok, %{reply: reply, backend_usage: usage}}}
    )
  end

  defp sync!(call), do: :sys.get_state(call.pid)

  # The worker does the kill, so the trigger waits until the target has taken
  # this monitor in.
  defp monitored!(pid) do
    ref = Process.monitor(pid)
    assert {:monitored_by, monitors} = Process.info(pid, :monitored_by)
    assert self() in monitors
    ref
  end

  # Delivers the newest armed timer of `kind`: an older one's token is stale.
  defp fire!(call, kind) do
    sync!(call)
    message = latest_timer!(kind)
    send(call.pid, message)
    message
  end

  defp latest_timer!(kind) do
    assert_receive {:scheduled, {:phone_call_timer, ^kind, _token} = message, _ms}
    newest_timer(kind, message)
  end

  defp newest_timer(kind, last) do
    receive do
      {:scheduled, {:phone_call_timer, ^kind, _token} = message, _ms} ->
        newest_timer(kind, message)
    after
      0 -> last
    end
  end

  # Moves the monotonic clock past any speech the worker has taken in, so an
  # end does not wait for it.
  defp quiet!(ctx, call), do: Fakes.advance_clock!(ctx.clock, call.pid, 60_000)

  defp vendor_error!(call, message, code) do
    event!(
      call,
      {:vendor_error,
       %{
         type: "invalid_request_error",
         code: code,
         message: message,
         param: nil,
         client_event_id: nil,
         event_id: nil
       }}
    )
  end

  # The recipient hangs up: a confirmed close, nothing kept by it.
  defp close_out!(call) do
    closed!(call, 30, "remote_hangup")
    assert_receive {:extract, _entries, _facts, _opts}
  end

  defp ended!(call) do
    pid = call.pid
    assert_receive {:phone_call_ended, id, report}
    assert id == call.id
    assert_receive {:EXIT, ^pid, :normal}
    report
  end

  # The documented end: one hangup, the drain, `session.closed`, the report.
  defp hung_up_and_closed!(call, seconds) do
    session = call.session
    assert_receive {:hangup, _task, ^session}
    assert_receive {:scheduled, {:phone_call_timer, :drain, _token}, 5_000}
    closed!(call, seconds)
    ended!(call)
  end

  defp row!(ctx, id) do
    {:ok, row} = Ledger.get(id, server: ctx.repo)
    row
  end

  defp consume!(ctx, id, counter, times) do
    for _ <- 1..times, do: {:ok, _row} = Ledger.consume(id, counter, server: ctx.repo)
    :ok
  end

  # The worker's overrides for a call admitted on `engine`'s profile, its
  # section calling with that engine. Either reaches the worker through the
  # same seam, here the fake transport.
  defp engine(:gpt_live), do: %{}

  defp engine(:grok) do
    %{
      row_profile: CarrierProfile.fetch!("telnyx_credential_grok_v1"),
      row_voice: "eve",
      config: fn -> %{Fakes.config() | engine: "xai_realtime", voice: "eve"} end
    }
  end

  # --- dispatch -----------------------------------------------------------------------

  describe "dispatch" do
    test "claims the dispatch, then sends one create with the snapshot and the brief's numbers",
         ctx do
      call = start!(ctx)
      {task, request} = create!()

      row = row!(ctx, call.id)
      assert row.status == "dispatching"
      assert %DateTime{} = row.dispatch_claimed_at

      # The seam's request, naming nothing of an engine: the transport makes
      # its own of it (GPT-Live's: `OpenAILive.TransportTest`).
      assert request |> Map.keys() |> Enum.sort() ==
               ~w(api_key caller_number context destination instructions model parent_session
                  session_id sip_password sip_username voice)a

      # The call's telemetry identifiers, for an engine that calls a model
      # provider itself and reports it correlated to this call.
      assert request.session_id == "phone_call_" <> call.id
      assert request.parent_session == row!(ctx, call.id).request_id

      assert request.model == "gpt-live-1"
      assert request.voice == "marin"
      assert request.destination == "+12125550101"
      assert request.api_key == "sk-invented-phone-key"
      assert [_brief_text, _how_it_opens] = request.context
      assert request.instructions =~ "Delegation policy"
      assert request.caller_number == Fakes.caller()
      assert request.sip_username == "fermixtrunk01"
      assert request.sip_password == "invented-trunk-secret"

      assert_receive {:scheduled, {:phone_call_timer, :create_watchdog, _token}, 90_000}

      # The credentials live in the create's task, never in the worker: not
      # anywhere in its state's bytes, whatever its printing hides.
      held = :erlang.term_to_binary(sync!(call))
      assert :binary.match(held, "invented-trunk-secret") == :nomatch
      assert :binary.match(held, "sk-invented-phone-key") == :nomatch

      vendor = %{message: "Rate limit reached", code: "rate_limit_exceeded", type: "requests"}
      Fakes.answer(task, {:error, {:rejected, 429, vendor}})

      report = ended!(call)
      assert report.status == "failed"
      assert report.failure_reason == "create_rejected: HTTP 429"
      assert report.vendor_message == "Rate limit reached"
      assert report.voice_seconds == 0
      assert report.usage_state == "voice_duration_confirmed"
      assert report.outcome == "unknown"
      refute_received {:create, _task, _request}
      refute_received {:attach, _sideband, _session, _key}
    end

    # A voice vendor's refusal on a socket (Grok's) comes with no HTTP status:
    # the failure word names none, and the vendor's words stay its own.
    test "a refusal that came with no HTTP status: failed, the word naming no status", ctx do
      call = start!(ctx)
      {task, _request} = create!()

      vendor = %{message: "Invalid API key", code: "invalid_api_key", type: nil}
      Fakes.answer(task, {:error, {:rejected, nil, vendor}})

      report = ended!(call)
      assert report.status == "failed"
      assert report.failure_reason == "create_rejected"
      assert report.vendor_message == "Invalid API key"
      assert report.voice_seconds == 0
    end

    test "phone calls turned off before the claim: failed, nothing claimed or dialed", ctx do
      call = start!(ctx, %{config: fn -> %{Fakes.config() | enabled: false} end})

      report = ended!(call)
      assert report.status == "failed"
      assert report.failure_reason == "phone_calls_disabled"
      assert is_nil(row!(ctx, call.id).dispatch_claimed_at)
      refute_received {:create, _task, _request}
    end

    test "a credential missing at the I/O boundary: failed, nothing claimed or dialed", ctx do
      missing = fn %Config{}, %CarrierProfile{} -> {:error, :sip_password_missing} end
      call = start!(ctx, %{credentials: missing})

      report = ended!(call)
      assert report.failure_reason == "sip_password_missing"
      assert Readiness.sentence(:sip_password_missing) =~ "password"
      assert is_nil(row!(ctx, call.id).dispatch_claimed_at)
      refute_received {:create, _task, _request}
    end

    test "readiness is asked once more, over the section read for it and this worker's backend",
         ctx do
      test = self()

      readiness = fn inputs ->
        send(test, {:readiness, inputs})
        Fakes.readiness(inputs)
      end

      call = start!(ctx, %{readiness: readiness})
      assert_receive {:readiness, inputs}
      assert Keyword.fetch!(inputs, :config) == Fakes.config()
      assert Keyword.fetch!(inputs, :profile) == CarrierProfile.default()
      assert Keyword.fetch!(inputs, :call_backend?) == true
      {task, _request} = create!()
      Fakes.answer(task, {:error, {:not_sent, :econnrefused}})
      assert ended!(call).failure_reason =~ "create_not_sent"
      refute_received {:readiness, _again}
    end

    # The row decides, never the setting of the moment (M108 §09): a section
    # whose engine changed since admission changes nothing the call reads,
    # its readiness, its credentials and its create all the row's profile's.
    for {row_id, section_engine, section_voice} <- [
          {"telnyx_credential_v1", "xai_realtime", "eve"},
          {"telnyx_credential_grok_v1", "openai_live", "marin"}
        ] do
      @moved {row_id, section_engine, section_voice}
      test "a call admitted on #{row_id} keeps its profile when the section moves to " <>
             section_engine,
           ctx do
        {row_id, section_engine, section_voice} = @moved
        profile = CarrierProfile.fetch!(row_id)
        row_voice = Config.default_voice(profile)
        test = self()

        readiness = fn inputs ->
          send(test, {:readiness, inputs})
          Fakes.readiness(inputs)
        end

        credentials = fn config, used ->
          send(test, {:credentials, used})
          Fakes.credentials(config, used)
        end

        section = fn -> %{Fakes.config() | engine: section_engine, voice: section_voice} end

        wiring = [sip_helper_path: "/invented/fermix-sip", base_url: "http://127.0.0.1:9"]

        call =
          start!(ctx, %{
            row_profile: profile,
            row_voice: row_voice,
            readiness: readiness,
            credentials: credentials,
            config: section,
            transport_opts: wiring
          })

        assert_receive {:readiness, inputs}
        assert Keyword.fetch!(inputs, :profile) == profile
        # Judged in the world the call runs in: the worker's own wiring.
        assert Keyword.fetch!(inputs, :transport_opts) == wiring
        assert Keyword.fetch!(inputs, :config).engine == section_engine
        assert_receive {:credentials, ^profile}

        {task, request} = create!()
        assert {request.model, request.voice} == {profile.model, row_voice}
        assert row!(ctx, call.id).carrier_profile == row_id

        Fakes.answer(task, {:error, {:not_sent, :econnrefused}})
        assert ended!(call).failure_reason =~ "create_not_sent"
      end
    end

    # The worker's check at dispatch reads the helper where its own wiring
    # says the call's bridge will start it, not where a release keeps it.
    for {label, present?} <- [{"there", true}, {"missing", false}] do
      @present present?
      @tag :tmp_dir
      test "readiness at dispatch judges the helper of the worker's own wiring: #{label}", ctx do
        helper = Path.join(ctx.tmp_dir, "fermix-sip")
        if @present, do: File.write!(helper, "#!/bin/sh\n")

        host = [
          api_key?: true,
          api_key_unsendable?: false,
          sip_password?: true,
          primary?: true,
          durable_memory?: true,
          route?: true
        ]

        call =
          start!(ctx, %{
            row_profile: CarrierProfile.fetch!("telnyx_credential_grok_v1"),
            row_voice: "eve",
            readiness: fn inputs -> Readiness.current(inputs ++ host) end,
            config: fn -> %{Fakes.config() | engine: "xai_realtime", voice: "eve"} end,
            transport_opts: [sip_helper_path: helper]
          })

        if @present do
          {task, _request} = create!()
          Fakes.answer(task, {:error, {:not_sent, :econnrefused}})
          assert ended!(call).failure_reason =~ "create_not_sent"
        else
          assert ended!(call).failure_reason == "phone_helper_missing"
          refute_received {:create, _task, _request}
        end
      end
    end

    for {name, delegate} <- [none: nil, not_a_delegate: String] do
      @delegate delegate
      test "with no usable backend (#{name}): failed in Readiness's words, nothing dialed",
           ctx do
        call = start!(ctx, %{delegate: @delegate})

        report = ended!(call)
        assert report.status == "failed"
        assert report.failure_reason == "call_backend_missing"
        assert is_nil(row!(ctx, call.id).dispatch_claimed_at)
        refute_received {:create, _task, _request}
        refute_received {:delegate_run, _request}
      end
    end

    test "a requirement lost since admission: failed naming each, in Readiness's words", ctx do
      Fakes.script(:readiness, {:needs_setup, [:openai_api_key_missing, :sip_username_missing]})
      call = start!(ctx)

      report = ended!(call)
      assert report.failure_reason == "openai_api_key_missing; sip_username_missing"
      assert is_nil(row!(ctx, call.id).dispatch_claimed_at)
      refute_received {:create, _task, _request}
    end

    test "a prompt over its bound: failed, nothing claimed or dialed", ctx do
      call = start!(ctx, %{prompt: PromptTooLarge})

      assert ended!(call).failure_reason == "prompt_too_large: input"
      assert is_nil(row!(ctx, call.id).dispatch_claimed_at)
      refute_received {:create, _task, _request}
    end

    test "a row the Manager ended before the claim is never dialed", ctx do
      call =
        start!(ctx, %{}, fn id ->
          {:ok, _row} = Ledger.fail_undispatched(id, "cancelled_by_owner", @t0, server: ctx.repo)
        end)

      report = ended!(call)
      assert report.status == "failed"
      assert report.failure_reason == "dispatch_claim_refused: failed"
      refute_received {:create, _task, _request}
    end

    test "a create provably not sent: failed in its own words, sent once", ctx do
      call = start!(ctx)
      {task, _request} = create!()
      Fakes.answer(task, {:error, {:not_sent, :proxy_unsupported_transport}})

      report = ended!(call)
      assert report.status == "failed"
      assert report.failure_reason == "create_not_sent: :proxy_unsupported_transport"
      refute_received {:create, _task, _request}
    end

    test "a create whose answer was lost: dispatch_unknown, never sent again, nothing hung up",
         ctx do
      call = start!(ctx)
      {task, _request} = create!()
      Fakes.answer(task, {:error, {:unknown, {:transport, :timeout}}})

      report = ended!(call)
      assert report.status == "dispatch_unknown"
      assert report.outcome == "unknown"
      assert report.usage_state == "incomplete"
      assert is_nil(report.voice_seconds)
      refute_received {:create, _task, _request}
      refute_received {:hangup, _task, _session}
      refute_received {:attach, _sideband, _session, _key}
    end

    test "a create with no answer by the watchdog is stopped and unknown, never sent again",
         ctx do
      call = start!(ctx)
      {task, _request} = create!()
      task_ref = monitored!(task)
      fire!(call, :create_watchdog)

      assert_receive {:DOWN, ^task_ref, :process, ^task, :killed}
      report = ended!(call)
      assert report.status == "dispatch_unknown"
      assert report.failure_reason =~ "create_unknown"
      refute_received {:create, _task, _request}
    end

    test "a create task that crashes leaves the dispatch unknown", ctx do
      Fakes.script(:create, :crash)

      capture_log(fn ->
        call = start!(ctx)
        assert_receive {:create, _task, _request}
        report = ended!(call)
        assert report.status == "dispatch_unknown"
        assert report.failure_reason =~ "create_stopped"
      end)

      refute_received {:create, _task, _request}
    end

    # A crash's top frame carries its arguments: here the create request, with
    # the key, the trunk password, the number and the brief. The words the row
    # keeps of it, which the owner's report and the call's trace read, are the
    # crash's codes alone.
    test "a create task that crashes is recorded by the crash's codes, never its request", ctx do
      crash = fn request ->
        args = [request.api_key, request.sip_password, request.destination]
        exit({:shutdown, {:function_clause, [{Fakes.Transport, :create_session, args, []}]}})
      end

      Fakes.script(:create, {:by, crash})
      call = start!(ctx)
      assert_receive {:create, _task, _request}
      report = ended!(call)

      assert report.status == "dispatch_unknown"
      assert report.failure_reason =~ "create_stopped"
      assert report.failure_reason =~ "{:create_stopped, {:shutdown, {:function_clause, [{"

      for secret <- ["sk-invented-phone-key", "invented-trunk-secret", "5550101", "Calloway"],
          do: refute(report.failure_reason =~ secret, secret)
    end

    test "a dispatch claim that times out dials nothing and says so", ctx do
      Fakes.script({:ledger, :claim_dispatch}, {:result, {:error, :timeout}})
      call = start!(ctx)

      report = ended!(call)
      assert report.status == "failed"
      assert report.failure_reason == "dispatch_claim_timeout"
      refute_received {:create, _task, _request}
    end

    test "the create speaks in the voice the call was admitted with, not today's setting",
         ctx do
      call =
        start!(ctx, %{
          row_voice: "cedar",
          config: fn -> %{Fakes.config() | voice: "marin"} end
        })

      {task, request} = create!()
      assert request.voice == "cedar"
      Fakes.answer(task, {:error, {:not_sent, :proxy_unsupported_transport}})
      ended!(call)
    end

    # Shown by the refusal only the GPT-Live transport gives over this wiring:
    # the fake transport would have told the sink of the create instead.
    test "with no transport in its start args, it dials through its row's profile's", ctx do
      brief = brief!()
      row = admit!(ctx, brief, "marin")

      args =
        %{
          call_id: row.id,
          row: row,
          brief: brief,
          manager: self(),
          repo: ctx.repo,
          now_fn: fn -> @t0 end,
          session_id: "phone_call_" <> row.id,
          parent_session: row.request_id,
          registry: ctx.registry,
          transport_opts: [refused: :test_build]
        }
        |> Map.merge(Map.delete(Fakes.seams(ctx.clock), :transport))

      assert CarrierProfile.fetch!(row.carrier_profile).transport == OpenAILive.Transport

      {:ok, pid} = Call.start_link(args)
      report = ended!(%{pid: pid, id: row.id})

      assert report.status == "failed"
      assert report.failure_reason == "create_not_sent: :test_build"
      refute_received {:create, _task, _request}
    end
  end

  # --- attaching --------------------------------------------------------------------

  describe "attaching" do
    test "records the session first, then attaches once and arms the row's deadlines", ctx do
      call = ctx |> start!() |> created!()

      row = row!(ctx, call.id)
      assert row.status == "connecting"
      assert row.provider_session_id == @session
      assert_receive {:scheduled, {:phone_call_timer, :ringing, _token}, 60_000}
      assert_receive {:scheduled, {:phone_call_timer, :deadline, _token}, 600_000}
      assert_receive {:scheduled, {:phone_call_timer, :attach, _token}, 10_000}

      Call.cancel(call.pid, :owner)
      assert_receive {:sideband_stopped, _sideband}
      assert_receive {:hangup, _task, @session}
      assert ended!(call).status == "closure_unconfirmed"
    end

    test "a failed attach hangs up the known session once and never reconnects", ctx do
      call = ctx |> start!() |> created!()
      sideband!(call, {:attach_failed, {:http_status, 404, "Not Found"}})

      assert_receive {:hangup, _task, @session}

      assert_receive {:extract, [], %{answered: false, end_reason: :connection_lost}, _opts}

      report = ended!(call)
      assert report.status == "closure_unconfirmed"
      assert report.failure_reason == "attach_failed"
      assert report.usage_state == "incomplete"
      refute_received {:attach, _sideband, _session, _key}
      refute_received {:hangup, _task, _session}
    end

    test "an attach late past its deadline is stopped, and the call hung up once", ctx do
      call = ctx |> start!() |> created!()
      fire!(call, :attach)

      sideband = call.sideband
      assert_receive {:sideband_stopped, ^sideband}
      assert_receive {:hangup, _task, @session}
      report = ended!(call)
      assert report.status == "closure_unconfirmed"
      assert report.failure_reason == "attach_timeout"
      refute_received {:attach, _sideband, _session, _key}
    end

    test "a sideband that cannot start: the session is hung up, closure unconfirmed", ctx do
      Fakes.script(:attach, {:error, :proxy_unsupported_transport})

      capture_log(fn ->
        call = start!(ctx)
        {task, _request} = create!()
        Fakes.answer(task, {:ok, %{session_id: @session, http_status: 200, transport_type: nil}})

        assert_receive {:hangup, _task, @session}
        report = ended!(call)
        assert report.status == "closure_unconfirmed"
        assert report.failure_reason == "attach_failed"
      end)

      refute_received {:attach, _sideband, _session, _key}
    end

    test "the carrier's own call id, when the transport gives one, is recorded with the session",
         ctx do
      call = start!(ctx)
      {task, _request} = create!()

      Fakes.answer(
        task,
        {:ok, %{session_id: @session, carrier_call_id: "invented-call-0094@carrier.test"}}
      )

      assert_receive {:attach, _sideband, @session, _key}
      row = row!(ctx, call.id)

      assert {row.provider_session_id, row.carrier_call_id} ==
               {@session, "invented-call-0094@carrier.test"}
    end

    test "a create that names no carrier call id leaves the row's empty", ctx do
      call = ctx |> start!() |> created!()
      assert is_nil(row!(ctx, call.id).carrier_call_id)
    end

    test "a carrier call id the ledger refuses is hung up by the session, never attached", ctx do
      capture_log(fn ->
        call = start!(ctx)
        {task, _request} = create!()
        Fakes.answer(task, {:ok, %{session_id: @session, carrier_call_id: "no spaces allowed"}})

        assert_receive {:hangup, _task, @session}
        assert ended!(call).failure_reason == "session_not_recorded"
        assert is_nil(row!(ctx, call.id).provider_session_id)
      end)

      refute_received {:attach, _sideband, _session, _key}
    end

    test "a session id the ledger refuses is still hung up, never attached", ctx do
      capture_log(fn ->
        call = start!(ctx)
        {task, _request} = create!()

        {:ok, _row} =
          Ledger.record_session(call.id, "sess_someone_else", @t0, server: ctx.repo)

        Fakes.answer(
          task,
          {:ok, %{session_id: @session, http_status: 201, transport_type: "sip"}}
        )

        assert_receive {:hangup, _task, @session}
        report = ended!(call)
        assert report.status == "closure_unconfirmed"
        assert report.failure_reason == "session_not_recorded"
      end)

      refute_received {:attach, _sideband, _session, _key}
    end

    test "a session record that times out is hung up, never attached", ctx do
      Fakes.script({:ledger, :record_session}, {:result, {:error, :timeout}})

      capture_log(fn ->
        call = ctx |> start!()
        {task, _request} = create!()

        Fakes.answer(
          task,
          {:ok, %{session_id: @session, http_status: 201, transport_type: "sip"}}
        )

        assert_receive {:hangup, _task, @session}
        assert ended!(call).failure_reason == "session_not_recorded"
      end)

      refute_received {:attach, _sideband, _session, _key}
    end

    # The deadlines are the row's absolute ones. The ring bound starts when the
    # session exists, so a slow create never eats it; the call's operational
    # deadline is still measured from the dispatch claim.
    test "a slow create leaves the whole ring bound and what remains of the call's", ctx do
      wall = :atomics.new(1, [])
      now_fn = fn -> DateTime.add(@t0, :atomics.get(wall, 1), :millisecond) end
      call = start!(ctx, %{now_fn: now_fn})
      {task, _request} = create!()

      # Claimed: the call's deadline is stamped, the ring window is not yet.
      claimed = row!(ctx, call.id)
      assert claimed.call_deadline_at == DateTime.add(@t0, 600, :second)
      assert is_nil(claimed.ringing_deadline_at)

      :atomics.put(wall, 1, 45_000)
      Fakes.answer(task, {:ok, %{session_id: @session, http_status: 201, transport_type: "sip"}})

      # The ring timer is armed from the row the session's record returns.
      assert_receive {:scheduled, {:phone_call_timer, :ringing, _token}, 60_000}
      assert_receive {:scheduled, {:phone_call_timer, :deadline, _token}, 555_000}
      assert row!(ctx, call.id).ringing_deadline_at == DateTime.add(@t0, 105, :second)
      assert row!(ctx, call.id).call_deadline_at == DateTime.add(@t0, 600, :second)
    end
  end

  # --- progress -------------------------------------------------------------------------

  describe "progress" do
    test "ringing is optional, a late ringing never regresses, a second answer changes nothing",
         ctx do
      call = live!(ctx)
      sync!(call)
      row = row!(ctx, call.id)
      assert row.status == "active"
      assert %DateTime{} = row.answered_at
      assert is_nil(row.ringing_at)

      event!(call, {:ringing, %{session_id: @session, event_id: "evt_late_ringing"}})
      event!(call, {:answered, %{session_id: @session, event_id: "evt_answered_again"}})
      sync!(call)
      assert row!(ctx, call.id).status == "active"
      refute_received {:said, nil, _opening}

      quiet!(ctx, call)
      Call.cancel(call.pid, :owner)
      assert hung_up_and_closed!(call, 3).status == "ended"
    end

    # Every message names its connection, and the worker acts only on its
    # own: one from a connection it never attached, or has let go, changes
    # nothing, whatever it says.
    test "a message from a connection that is not the call's own is ignored", ctx do
      call = live!(ctx)
      other = %{call | sideband: self()}

      said!(other, :remote, "Words from another connection.")
      closed!(other, 12, "remote_hangup")
      sideband!(other, {:closed, :connection_lost})

      assert sync!(call).transcript_bytes == 0
      assert row!(ctx, call.id).status == "active"
      refute_received {:hangup, _task, _session}

      quiet!(ctx, call)
      Call.cancel(call.pid, :owner)
      assert hung_up_and_closed!(call, 3).status == "ended"
    end

    test "the recipient's words make the call active when answered was missed", ctx do
      call = ctx |> start!() |> created!() |> attached!()
      event!(call, {:ringing, %{session_id: @session, event_id: "evt_ringing"}})
      said!(call, :remote, "Calloway Bistro, how can I help?")

      sync!(call)
      assert row!(ctx, call.id).status == "active"
      # Someone spoke first: the voice answers them, and no opening is armed or said.
      refute_received {:scheduled, {:phone_call_timer, :opening, _token}, _ms}
      refute_received {:said, nil, _opening}

      # Its ringing timer was stopped: a late expiry ends nothing.
      fire!(call, :ringing)
      sync!(call)
      refute_received {:hangup, _task, _session}

      quiet!(ctx, call)
      Call.cancel(call.pid, :owner)
      hung_up_and_closed!(call, 9)
    end

    test "on answer the opening waits for the recipient, and goes once when nobody speaks",
         ctx do
      call = ctx |> start!() |> created!() |> attached!()
      event!(call, {:answered, %{session_id: @session, event_id: "evt_answered"}})

      assert_receive {:scheduled, {:phone_call_timer, :opening, _token} = opening, 2_000}
      sync!(call)
      refute_received {:said, nil, _opening}

      send(call.pid, opening)
      assert_receive {:said, nil, text}
      assert is_binary(text) and text != ""

      # Its expiry again, or a second answer, says nothing more.
      send(call.pid, opening)
      event!(call, {:answered, %{session_id: @session, event_id: "evt_answered_again"}})
      sync!(call)
      refute_received {:said, nil, _again}
    end

    test "a recipient who speaks within the wait is answered by the voice: no opening", ctx do
      call = ctx |> start!() |> created!() |> attached!()
      event!(call, {:answered, %{session_id: @session, event_id: "evt_answered"}})
      assert_receive {:scheduled, {:phone_call_timer, :opening, _token} = opening, 2_000}

      said!(call, :remote, "Hello?")
      send(call.pid, opening)
      sync!(call)
      refute_received {:said, nil, _opening}
    end

    # A transport that knows the recipient began to speak says so before any
    # of their words (Grok's, whose transcription comes when they stop): the
    # recipient is heard from then on, exactly as by their first words.
    test "a speech start within the wait means no opening, however late the words come", ctx do
      call = ctx |> start!() |> created!() |> attached!()
      event!(call, {:answered, %{session_id: @session, event_id: "evt_answered"}})
      assert_receive {:scheduled, {:phone_call_timer, :opening, _token} = opening, 2_000}

      event!(call, {:remote_speech_started, %{event_id: nil}})
      send(call.pid, opening)
      sync!(call)
      refute_received {:said, nil, _opening}

      # Their words arrive long after the wait: still no opening.
      said!(call, :remote, "Calloway Bistro, good evening, how can I help you today?")
      send(call.pid, opening)
      sync!(call)
      refute_received {:said, nil, _opening}
      refute :sys.get_state(call.pid).opening_sent?
    end

    test "a speech start after the opening was said changes nothing of the opening", ctx do
      call = live!(ctx)
      event!(call, {:remote_speech_started, %{event_id: nil}})
      sync!(call)
      refute_received {:said, nil, _again}
      assert row!(ctx, call.id).status == "active"
    end

    test "a speech start makes the call active when answered was missed", ctx do
      call = ctx |> start!() |> created!() |> attached!()
      event!(call, {:ringing, %{session_id: @session, event_id: "evt_ringing"}})
      event!(call, {:remote_speech_started, %{event_id: nil}})

      sync!(call)
      assert row!(ctx, call.id).status == "active"
      refute_received {:scheduled, {:phone_call_timer, :opening, _token}, _ms}
      refute_received {:said, nil, _opening}
      # It carries no words: nothing is added to the transcript.
      assert :sys.get_state(call.pid).transcript == []

      quiet!(ctx, call)
      Call.cancel(call.pid, :owner)
      hung_up_and_closed!(call, 4)
    end

    test "nothing is sent once the call is ending", ctx do
      call = ctx |> start!() |> created!() |> attached!()
      event!(call, {:answered, %{session_id: @session, event_id: "evt_answered"}})
      assert_receive {:scheduled, {:phone_call_timer, :opening, _token} = opening, 2_000}

      Call.cancel(call.pid, :owner)
      send(call.pid, opening)
      hung_up_and_closed!(call, 2)
      refute_received {:said, nil, _opening}
    end

    test "no answer by the ringing deadline: hung up once, ended as no answer", ctx do
      call = ctx |> start!() |> created!() |> attached!()
      event!(call, {:ringing, %{session_id: @session, event_id: "evt_ringing"}})
      fire!(call, :ringing)

      report = hung_up_and_closed!(call, 0)
      assert_receive {:extract, [], %{answered: false, end_reason: :no_answer}, _opts}
      assert report.status == "ended"
      assert report.failure_reason == "no_answer"
      assert report.usage_state == "voice_duration_confirmed"
      refute_received {:hangup, _task, _session}
    end

    test "the operational deadline hangs up an answered call", ctx do
      call = live!(ctx)
      quiet!(ctx, call)
      fire!(call, :deadline)

      report = hung_up_and_closed!(call, 600)
      assert_receive {:extract, _entries, %{answered: true, end_reason: :deadline}, _opts}
      assert report.failure_reason == "call_deadline_reached"
      assert report.voice_seconds == 600
    end

    test "recipient silence ends the call; each of their words re-arms the bound", ctx do
      call = live!(ctx)
      assert_receive {:scheduled, {:phone_call_timer, :silence, _token} = first, 120_000}
      said!(call, :remote, "One moment, please.")
      sync!(call)

      send(call.pid, first)
      sync!(call)
      refute_received {:hangup, _task, _session}

      quiet!(ctx, call)
      fire!(call, :silence)
      report = hung_up_and_closed!(call, 130)
      assert report.failure_reason == "recipient_silence_timeout"
    end

    test "the recipient hangs up: no hangup request, ended, final usage confirmed", ctx do
      call = live!(ctx)
      usage!(call, 41.2)
      sync!(call)
      assert row!(ctx, call.id).voice_seconds == 42

      closed!(call, 42.5, "remote_hangup")

      sideband = call.sideband
      assert_receive {:closed_by_worker, ^sideband}
      assert_receive {:extract, _entries, %{answered: true, end_reason: :hangup}, _opts}
      report = ended!(call)
      assert report.status == "ended"
      assert report.voice_seconds == 43
      assert report.usage_state == "voice_duration_confirmed"
      assert is_nil(report.failure_reason)
      refute_received {:hangup, _task, _session}
    end

    # The row the closure settles and the report the Manager writes keep one
    # voice time: a part of a second rounds up in both (`Ledger.whole_voice_seconds/1`).
    test "a call's settled and reported voice times are the same whole seconds", ctx do
      call = live!(ctx)
      closed!(call, 42.2, "remote_hangup")
      report = ended!(call)

      assert report.usage_state == "voice_duration_confirmed"
      assert report.voice_seconds == 43
      assert row!(ctx, call.id).voice_seconds == report.voice_seconds
    end

    test "an unconfirmed call reports the voice time its last usage recorded", ctx do
      call = live!(ctx)
      usage!(call, 12.3)
      sync!(call)
      recorded = row!(ctx, call.id).voice_seconds
      assert recorded == 13

      capture_log(fn -> sideband!(call, {:closed, :connection_lost}) end)
      assert_receive {:hangup, _task, @session}
      report = ended!(call)

      assert report.usage_state == "incomplete"
      assert report.voice_seconds == recorded
    end

    test "a failed call is hung up once and reported failed in the carrier's words", ctx do
      call = ctx |> start!() |> created!() |> attached!()

      event!(
        call,
        {:call_failed,
         %{session_id: @session, code: "sip_486", message: "Busy Here", param: nil, event_id: nil}}
      )

      report = hung_up_and_closed!(call, 0)
      assert_receive {:extract, [], %{answered: false, end_reason: :failed}, _opts}
      assert report.status == "failed"
      assert report.vendor_message == "Busy Here"
      assert report.failure_reason == "call_failed"
    end

    # A transport that found the failure itself names it (`CallTransport`'s
    # `call_failed` reason): its own failure word, nothing of its own to
    # quote, and whatever the vendor said before it kept as it was.
    test "a failure the transport named ends in its own word, its kept words the vendor's", ctx do
      call = ctx |> start!() |> created!() |> attached!()
      vendor_error!(call, "Conversation item not found.", "item_not_found")

      event!(
        call,
        {:call_failed,
         %{
           session_id: @session,
           reason: "audio_not_agreed",
           code: nil,
           message: nil,
           param: nil,
           event_id: nil
         }}
      )

      assert_receive {:hangup, _task, @session}
      capture_log(fn -> sideband!(call, {:closed, :local_close}) end)
      report = ended!(call)
      assert_receive {:extract, [], %{answered: false, end_reason: :failed}, _opts}
      assert report.status == "closure_unconfirmed"
      assert report.failure_reason == "audio_not_agreed"
      assert report.vendor_message == "Conversation item not found."
    end

    # An error that carries no words of its own (a refused key's on Grok,
    # whose reason is its type) leaves the words kept before it; GPT-Live's
    # one difference: an error with neither a message nor a code no longer
    # erases the words of an earlier one.
    test "an error with no words keeps the words an earlier one kept", ctx do
      call = live!(ctx)
      vendor_error!(call, "Conversation item not found.", "item_not_found")
      vendor_error!(call, nil, nil)
      close_out!(call)

      assert ended!(call).vendor_message == "Conversation item not found."
    end

    test "an error's code is its words where it gave no message", ctx do
      call = live!(ctx)
      vendor_error!(call, "Conversation item not found.", "item_not_found")
      vendor_error!(call, nil, "rate_limited")
      close_out!(call)

      assert ended!(call).vendor_message == "rate_limited"
    end
  end

  # --- the sideband lost ---------------------------------------------------------------

  describe "a lost sideband" do
    test "stops backend work before the hangup, never reconnects, closure unconfirmed", ctx do
      call = live!(ctx)
      request = running!(call, "del_1")
      usage!(call, 12.0)
      quiet!(ctx, call)

      capture_log(fn -> sideband!(call, {:closed, :connection_lost}) end)

      assert_receive {:hangup, _task, @session}
      report = ended!(call)
      assert Fakes.recorded() == [{:delegate_cancel, request.delegation_id}, {:hangup, @session}]
      assert report.status == "closure_unconfirmed"
      assert report.failure_reason == "sideband_lost"
      assert report.usage_state == "incomplete"
      assert report.voice_seconds == 12
      refute_received {:scheduled, {:phone_call_timer, :drain, _token}, _ms}
      refute_received {:attach, _sideband, _session, _key}
    end

    test "a sideband that exits without a close is lost the same way", ctx do
      call = live!(ctx)
      quiet!(ctx, call)
      capture_log(fn -> send(call.sideband, {:exit, :boom}) end)

      assert_receive {:hangup, _task, @session}
      report = ended!(call)
      assert report.status == "closure_unconfirmed"
      assert report.failure_reason == "sideband_lost"
    end

    test "a sideband that crashes is logged by the crash's codes, never the frame it held",
         ctx do
      call = live!(ctx)
      quiet!(ctx, call)
      frame = {Fakes.Sideband, :handle_frame, ["It ends in heron"], [line: 1]}

      log =
        capture_log(fn ->
          send(call.sideband, {:exit, {:function_clause, [frame]}})
          assert_receive {:hangup, _task, @session}
        end)

      assert ended!(call).failure_reason == "sideband_lost"
      assert log =~ "connection lost: {:exited, {:function_clause, [{"
      assert log =~ ":handle_frame, 1,"
      refute log =~ "heron"
    end
  end

  # --- the transcript --------------------------------------------------------------------

  describe "the transcript" do
    test "reaches the extraction as it arrived: in order, unmerged, with speakers and offsets",
         ctx do
      call = live!(ctx)
      said!(call, :remote, "Calloway ", 100, 600)
      said!(call, :remote, "Bistro.", 600, 900)
      said!(call, :assistant, " Hello, I am an AI assistant.", 1_000, 2_400)
      said!(call, :remote, "Yes?", nil, nil)
      quiet!(ctx, call)
      Call.cancel(call.pid, :owner)
      hung_up_and_closed!(call, 20)

      assert_receive {:extract, entries, %{answered: true, end_reason: :cancelled}, opts}

      assert entries == [
               %{speaker: :remote, text: "Calloway ", start_ms: 100, end_ms: 600},
               %{speaker: :remote, text: "Bistro.", start_ms: 600, end_ms: 900},
               %{
                 speaker: :assistant,
                 text: " Hello, I am an AI assistant.",
                 start_ms: 1_000,
                 end_ms: 2_400
               },
               %{speaker: :remote, text: "Yes?", start_ms: nil, end_ms: nil}
             ]

      assert opts[:session_id] == "phone_call_" <> call.id
      assert opts[:started_at] == @t0
    end

    test "at its byte bound the call ends with its evidence incomplete, and no reading", ctx do
      call = live!(ctx)
      chunk = String.duplicate("a", div(65_536, 4))
      for _ <- 1..4, do: said!(call, :remote, chunk)
      sync!(call)
      refute_received {:hangup, _task, _session}

      quiet!(ctx, call)
      said!(call, :remote, "b")

      report = hung_up_and_closed!(call, 300)
      assert report.failure_reason == "transcript_limit_reached"
      assert report.outcome == "unknown"
      assert report.outcome_facts["reason"] == "not_read"
      assert [%{speaker: "recipient", text: text}] = report.evidence
      assert byte_size(text) <= Limits.max_excerpt_bytes()
      refute_received {:extract, _entries, _facts, _opts}
    end
  end

  # --- delegations -------------------------------------------------------------------------

  describe "delegations" do
    test "consume a backend turn first, wait for late words, then run one scoped turn", ctx do
      call = live!(ctx)
      delegation!(call, "del_1")
      sync!(call)
      assert row!(ctx, call.id).core_turns == 1
      refute_received {:delegate_run, _request}
      assert_receive {:scheduled, {:phone_call_timer, {:settle, "del_1"}, _token} = settle, 1_000}

      said!(call, :remote, "For two at seven thirty.")
      sync!(call)
      send(call.pid, settle)

      assert_receive {:delegate_run, request}
      assert request.call_id == call.id
      assert request.delegation_id == "del_1"
      refute Map.has_key?(request, :revision)
      assert request.session_id == "phone_call_" <> call.id
      assert request.deadline_ms == 30_000
      assert request.max_steps == 12
      assert request.reply_to == call.pid
      assert request.brief == call.brief
      assert is_binary(request.handle) and byte_size(request.handle) >= 24
      assert List.last(request.window).text == "For two at seven thirty."
      assert_receive {:scheduled, {:phone_call_timer, {:turn_timeout, "del_1"}, _token}, 30_000}

      # The real turn's measure (`Agents.PhoneCallTurn`): tokens and loop
      # iterations, string keys, and no cost.
      answer!(call, request, "Seven thirty fits the brief.", %{
        "total_tokens" => 900,
        "iterations" => 2
      })

      assert_receive {:said, "del_1", "Seven thirty fits the brief."}

      quiet!(ctx, call)
      Call.cancel(call.pid, :owner)
      report = hung_up_and_closed!(call, 30)
      assert report.backend_usage == %{"total_tokens" => 900, "iterations" => 2, "turns" => 1}
    end

    test "backend usage sums each turn's measure and counts the turns that had none", ctx do
      call = live!(ctx)
      first = running!(call, "del_1")
      answer!(call, first, "Done.", %{"total_tokens" => 900, "iterations" => 2})
      assert_receive {:said, "del_1", "Done."}
      second = running!(call, "del_2")
      answer!(call, second, "Done again.", %{"total_tokens" => 300, "iterations" => 1})
      assert_receive {:said, "del_2", "Done again."}
      running!(call, "del_3")
      fire!(call, {:turn_timeout, "del_3"})

      quiet!(ctx, call)
      Call.cancel(call.pid, :owner)
      report = hung_up_and_closed!(call, 30)

      assert report.backend_usage == %{
               "total_tokens" => 1_200,
               "iterations" => 3,
               "turns" => 3,
               "turns_unmeasured" => 1
             }
    end

    test "one runs and one waits; a third is answered honestly, never queued", ctx do
      call = live!(ctx)
      delegation!(call, "del_1")
      delegation!(call, "del_2")
      delegation!(call, "del_3")

      assert_receive {:said, "del_3", busy}
      assert busy =~ "earlier request"
      sync!(call)
      assert row!(ctx, call.id).core_turns == 1

      fire!(call, {:settle, "del_1"})
      assert_receive {:delegate_run, first}
      answer!(call, first, "Done.")
      assert_receive {:said, "del_1", "Done."}

      sync!(call)
      assert row!(ctx, call.id).core_turns == 2
      fire!(call, {:settle, "del_2"})
      assert_receive {:delegate_run, %{delegation_id: "del_2"}}
      refute_received {:delegate_run, %{delegation_id: "del_3"}}
    end

    test "a repeated delegation id and another target run nothing", ctx do
      call = live!(ctx)
      delegation!(call, "del_1")
      delegation!(call, "del_1")
      delegation!(call, "del_9", "server")
      sync!(call)

      assert row!(ctx, call.id).core_turns == 1
      assert_receive {:scheduled, {:phone_call_timer, {:settle, "del_1"}, _token}, 1_000}
      refute_received {:scheduled, {:phone_call_timer, {:settle, _id}, _token}, _ms}
    end

    test "an answer acts only for this call and a delegation still running", ctx do
      call = live!(ctx)
      request = running!(call, "del_1")
      result = {:ok, %{reply: "A stale answer.", backend_usage: nil}}

      send(call.pid, {:phone_call_delegation, call.id, "del_other", result})
      send(call.pid, {:phone_call_delegation, "pc_000000000000", "del_1", result})
      sync!(call)
      refute_received {:said, _id, _text}

      answer!(call, request, "The current answer.")
      answer!(call, request, "The same answer again.")
      sync!(call)
      assert_received {:said, "del_1", "The current answer."}
      refute_received {:said, _id, _text}
    end

    test "a turn past its time is stopped, said so once, and its late answer is fenced", ctx do
      call = live!(ctx)
      request = running!(call, "del_1")
      fire!(call, {:turn_timeout, "del_1"})

      assert_receive {:delegate_cancel, _call_id, "del_1"}
      assert_receive {:said, "del_1", line}
      assert line =~ "taking too long"

      answer!(call, request, "Too late to say.")
      sync!(call)
      refute_received {:said, _id, _text}
      refute_received {:hangup, _task, _session}
    end

    test "an answer that arrives once the call is ending cannot speak", ctx do
      call = live!(ctx)
      request = running!(call, "del_1")
      quiet!(ctx, call)
      Call.cancel(call.pid, :owner)
      assert_receive {:delegate_cancel, _call_id, "del_1"}

      answer!(call, request, "Too late to say.")
      sync!(call)
      refute_received {:said, _id, _text}
      hung_up_and_closed!(call, 10)
    end

    test "the call's last backend turn spent: one honest line, and the call ends", ctx do
      call = live!(ctx, %{}, &consume!(ctx, &1, :core_turns, 8))
      delegation!(call, "del_1")

      assert_receive {:said, "del_1", line}
      assert line =~ "anything more"
      assert_receive {:scheduled, {:phone_call_timer, :speech, _token} = speech, 1_500}
      quiet!(ctx, call)
      send(call.pid, speech)

      report = hung_up_and_closed!(call, 60)
      assert report.failure_reason == "core_turn_limit_reached"
      refute_received {:delegate_run, _request}
    end

    test "a turn the delegate refuses to start is answered honestly", ctx do
      Fakes.script(:delegate_run, {:error, :queue_full})

      capture_log(fn ->
        call = live!(ctx)
        delegation!(call, "del_1")
        fire!(call, {:settle, "del_1"})
        assert_receive {:delegate_run, _request}
        assert_receive {:said, "del_1", line}
        assert line =~ "get that done"
      end)
    end

    test "a stuck stop of a timed-out turn is never waited on", ctx do
      Fakes.script(:delegate_cancel, :wait)
      call = live!(ctx)
      running!(call, "del_1")
      fire!(call, {:turn_timeout, "del_1"})

      assert_receive {:said, "del_1", line}
      assert line =~ "taking too long"
      assert_receive {:delegate_cancel_from, stopper}
      assert Process.alive?(call.pid)
      refute stopper == call.pid
    end
  end

  # --- the keypad -------------------------------------------------------------------------

  describe "press_keys/3" do
    defp press(ctx, call, handle, keys),
      do:
        Task.async(fn ->
          CallControls.press_keys(call.id, handle, keys, registry: ctx.registry)
        end)

    defp ack!(call, key, event_id),
      do: event!(call, {:dtmf_sent, %{key: key, client_event_id: event_id, event_id: nil}})

    test "one key per event, each counted first, the next only after its acknowledgement", ctx do
      call = live!(ctx)
      request = running!(call, "del_1")
      press = press(ctx, call, request.handle, "12#")

      assert_receive {:dtmf, "1", first}
      assert_receive {:scheduled, {:phone_call_timer, :dtmf_ack, _token}, 3_000}
      sync!(call)
      assert row!(ctx, call.id).dtmf_keys == 1
      refute_received {:dtmf, _key, _event_id}

      ack!(call, "1", first)
      assert_receive {:dtmf, "2", second}
      ack!(call, "2", second)
      assert_receive {:dtmf, "#", third}
      ack!(call, "#", third)

      assert {:ok, %{confirmed: "12#", unconfirmed: "", stopped: nil}} = Task.await(press)
      assert row!(ctx, call.id).dtmf_keys == 3
    end

    test "a missing acknowledgement stops the presses; the key is never sent again", ctx do
      call = live!(ctx)
      request = running!(call, "del_1")
      press = press(ctx, call, request.handle, "123")

      assert_receive {:dtmf, "1", first}
      ack!(call, "1", first)
      assert_receive {:dtmf, "2", second}
      fire!(call, :dtmf_ack)

      assert {:ok, %{confirmed: "1", unconfirmed: "23", stopped: :ack_timeout}} =
               Task.await(press)

      ack!(call, "2", second)
      sync!(call)
      refute_received {:dtmf, _key, _event_id}
      assert row!(ctx, call.id).dtmf_keys == 2
    end

    test "a refused key stops the presses in the vendor's terms", ctx do
      call = live!(ctx)
      request = running!(call, "del_1")
      press = press(ctx, call, request.handle, "9")
      assert_receive {:dtmf, "9", event_id}

      event!(
        call,
        {:vendor_error,
         %{
           type: "invalid_request_error",
           code: "dtmf_rejected",
           message: "Keypad input is not available.",
           param: nil,
           client_event_id: event_id,
           event_id: nil
         }}
      )

      assert {:ok, %{confirmed: "", unconfirmed: "9", stopped: :refused}} = Task.await(press)
    end

    test "refusals before any key, each in its own class", ctx do
      call = ctx |> start!() |> created!() |> attached!()
      request = running!(call, "del_1")
      opts = [registry: ctx.registry]

      assert {:error, :invalid_key} =
               CallControls.press_keys(call.id, request.handle, "12x", opts)

      too_many = String.duplicate("1", 33)

      assert {:error, :too_many_keys} =
               CallControls.press_keys(call.id, request.handle, too_many, opts)

      assert {:error, :unknown_call} =
               CallControls.press_keys("pc_0123456789ab", request.handle, "1", opts)

      assert {:error, :bad_handle} = CallControls.press_keys(call.id, "not-the-handle", "1", opts)
      # Not answered yet: there is no menu to press into.
      assert {:error, :not_active} = CallControls.press_keys(call.id, request.handle, "1", opts)

      event!(call, {:answered, %{session_id: @session, event_id: nil}})
      answer!(call, request, "Done.")
      assert_receive {:said, "del_1", "Done."}
      assert {:error, :stale_handle} = CallControls.press_keys(call.id, request.handle, "1", opts)
      refute_received {:dtmf, _key, _event_id}
    end

    test "the call's keys spent: refused before anything is sent", ctx do
      call = live!(ctx, %{}, &consume!(ctx, &1, :dtmf_keys, 32))
      request = running!(call, "del_1")

      assert {:error, {:cap_reached, :dtmf_keys}} =
               CallControls.press_keys(call.id, request.handle, "1", registry: ctx.registry)

      refute_received {:dtmf, _key, _event_id}
    end

    test "a second press while one waits is refused; an ending call stops the first", ctx do
      call = live!(ctx)
      request = running!(call, "del_1")
      press = press(ctx, call, request.handle, "12")
      assert_receive {:dtmf, "1", _event_id}

      assert {:error, :keypad_busy} =
               CallControls.press_keys(call.id, request.handle, "3", registry: ctx.registry)

      quiet!(ctx, call)
      Call.cancel(call.pid, :owner)

      assert {:ok, %{confirmed: "", unconfirmed: "12", stopped: :call_ending}} =
               Task.await(press)

      hung_up_and_closed!(call, 15)
    end

    test "a turn that runs out of time stops its presses; no key goes out after", ctx do
      call = live!(ctx)
      request = running!(call, "del_1")
      press = press(ctx, call, request.handle, "123")
      assert_receive {:dtmf, "1", first}

      fire!(call, {:turn_timeout, "del_1"})

      assert {:ok, %{confirmed: "", unconfirmed: "123", stopped: :turn_ended}} =
               Task.await(press)

      ack!(call, "1", first)
      sync!(call)
      refute_received {:dtmf, _key, _event_id}
    end

    test "a turn that answers stops what is left of its presses", ctx do
      call = live!(ctx)
      request = running!(call, "del_1")
      press = press(ctx, call, request.handle, "45")
      assert_receive {:dtmf, "4", first}
      ack!(call, "4", first)
      assert_receive {:dtmf, "5", _second}

      answer!(call, request, "Pressed.")

      assert {:ok, %{confirmed: "4", unconfirmed: "5", stopped: :turn_ended}} =
               Task.await(press)

      sync!(call)
      refute_received {:dtmf, _key, _event_id}
    end

    for {scripted, stopped} <- [
          {{:error, {:not_sent, :sideband_down}}, :not_sent},
          {{:error, {:unknown, :send_timeout}}, :send_unknown},
          {{:error, :invalid_dtmf_key}, :invalid_key}
        ] do
      test "a key the sideband answers #{inspect(scripted)} stops as #{stopped}", ctx do
        Fakes.script(:dtmf, unquote(Macro.escape(scripted)))
        call = live!(ctx)
        request = running!(call, "del_1")
        press = press(ctx, call, request.handle, "78")
        assert_receive {:dtmf, "7", _event_id}

        assert {:ok, %{confirmed: "", unconfirmed: "78", stopped: unquote(stopped)}} =
                 Task.await(press)

        sync!(call)
        refute_received {:dtmf, _key, _event_id}
      end
    end

    test "a key count that times out sends no key", ctx do
      Fakes.script({:ledger, {:consume, :dtmf_keys}}, {:result, {:error, :timeout}})
      call = live!(ctx)
      request = running!(call, "del_1")

      capture_log(fn ->
        assert {:ok, %{confirmed: "", unconfirmed: "1", stopped: :not_sent}} =
                 CallControls.press_keys(call.id, request.handle, "1", registry: ctx.registry)
      end)

      refute_received {:dtmf, _key, _event_id}
    end
  end

  # --- finish ----------------------------------------------------------------------------

  describe "finish/4" do
    # The finish tool's contract: hang up once the conversation is over. The
    # ending begins when the finish is taken; the turn that asked is retired,
    # its reply is never spoken (commentary is spoken aloud), and the hangup
    # waits only for the voice's own goodbye to go quiet.
    test ":done ends the call at once: the turn is retired, its reply is never said", ctx do
      call = live!(ctx)
      request = running!(call, "del_1")

      assert :ok =
               CallControls.finish(call.id, request.handle, :done, nil, registry: ctx.registry)

      # The voice is still saying goodbye: the hangup waits for it, bounded.
      assert_receive {:scheduled, {:phone_call_timer, :speech, _token} = speech, 1_500}

      answer!(call, request, "The recipient confirmed. His answer was a clear yes.")
      sync!(call)
      refute_received {:said, "del_1", _summary}
      refute_received {:hangup, _task, _session}

      quiet!(ctx, call)
      send(call.pid, speech)
      report = hung_up_and_closed!(call, 75)
      assert_receive {:extract, _entries, %{answered: true, end_reason: :hangup}, _opts}
      assert report.status == "ended"
      assert is_nil(report.failure_reason)
      refute_received {:said, "del_1", _late}
    end

    # Like a turn past its time: a backend turn ran, and its usage is unknown,
    # which is not zero.
    test "the turn a finish cuts counts as a backend turn whose usage is unknown", ctx do
      call = live!(ctx)
      first = running!(call, "del_1")
      answer!(call, first, "Eight works.", %{"total_tokens" => 120, "iterations" => 2})
      assert_receive {:said, "del_1", "Eight works."}

      request = running!(call, "del_2")
      quiet!(ctx, call)
      :ok = CallControls.finish(call.id, request.handle, :done, nil, registry: ctx.registry)
      answer!(call, request, "A summary.", %{"total_tokens" => 999, "iterations" => 9})

      report = hung_up_and_closed!(call, 40)

      assert report.backend_usage == %{
               "total_tokens" => 120,
               "iterations" => 2,
               "turns" => 2,
               "turns_unmeasured" => 1
             }
    end

    test ":done on a call its reading found nothing confirmed in ends finished, note kept",
         ctx do
      Fakes.script(:extract, {:result, {:ok, %Outcome{outcome: :finished, extraction: :ok}}})
      call = live!(ctx)
      request = running!(call, "del_1")
      note = "The reminder was passed on."

      assert :ok =
               CallControls.finish(call.id, request.handle, :done, note, registry: ctx.registry)

      answer!(call, request, "Goodbye.")
      quiet!(ctx, call)
      fire!(call, :speech)

      report = hung_up_and_closed!(call, 50)
      assert {report.status, report.outcome} == {"ended", "finished"}
      assert report.outcome_facts == %{"note" => note}
    end

    test ":needs_owner ends as needs_owner with the options heard and the turn's note", ctx do
      heard = %Outcome{
        outcome: :options,
        options: ["Sunday at 19:00"],
        excerpts: [%{speaker: :remote, text: "Sunday at seven?", start_ms: 10, end_ms: 20}]
      }

      Fakes.script(:extract, {:result, {:ok, heard}})
      call = live!(ctx)
      request = running!(call, "del_1")
      note = "They need a deposit, which the brief does not allow."

      assert :ok =
               CallControls.finish(call.id, request.handle, :needs_owner, note,
                 registry: ctx.registry
               )

      answer!(call, request, "The owner will follow up.")
      quiet!(ctx, call)
      fire!(call, :speech)

      report = hung_up_and_closed!(call, 50)
      refute_received {:said, "del_1", _reply}
      assert report.outcome == "needs_owner"

      assert Map.take(report.outcome_facts, ["options", "note"]) ==
               %{"options" => ["Sunday at 19:00"], "note" => note}

      assert [%{speaker: "recipient", text: "Sunday at seven?"}] = report.evidence
    end

    # The owner's decision: on voicemail or a machine, nothing is left on it.
    test ":voicemail hangs up at once and says nothing: no reply, no line, no wait", ctx do
      call = live!(ctx)
      request = running!(call, "del_1")
      # The machine's greeting is still playing; that is no reason to wait.
      said!(call, :assistant, "Hello, I am calling for")

      assert :ok =
               CallControls.finish(call.id, request.handle, :voicemail, nil,
                 registry: ctx.registry
               )

      assert_receive {:hangup, _task, @session}
      answer!(call, request, "Ending the call.")
      sync!(call)
      refute_received {:said, _id, _text}
      refute_received {:scheduled, {:phone_call_timer, :speech, _token}, _ms}

      hung_up_and_closed_after_hangup!(call, 8)
      assert_receive {:extract, _entries, %{answered: true, end_reason: :voicemail}, _opts}
      refute_received {:said, _id, _text}
    end

    # The turn asking for the finish is inside its own tool call: a stop now
    # would race that call and could kill it before its one tool event. It is
    # left to end by itself, retired and counted; the delegation waiting
    # behind it is dropped and never runs (one turn runs at a time,
    # `Limits.max_active_delegations/0`, so no other is running then).
    test "a finish asks no stop for the turn that made it, for every reason", ctx do
      for reason <- [:done, :needs_owner, :cannot_proceed, :voicemail] do
        call = live!(ctx)
        request = running!(call, "del_1")
        delegation!(call, "del_2")
        quiet!(ctx, call)

        :ok = CallControls.finish(call.id, request.handle, reason, nil, registry: ctx.registry)

        answer!(call, request, "A summary nobody on the line should hear.", %{
          "total_tokens" => 50
        })

        report = hung_up_and_closed!(call, 5)
        refute_received {:delegate_cancel, _call_id, _id}, "#{reason} stopped its own turn"
        refute_received {:delegate_run, %{delegation_id: "del_2"}}
        refute_received {:said, _id, _text}
        assert report.backend_usage == %{"turns" => 1, "turns_unmeasured" => 1}, "#{reason}"
        {:ok, _row} = Ledger.terminalize(call.id, "ended", %{ended_at: @t0}, server: ctx.repo)
      end
    end

    test "a finishing turn's late answer, a reply or a failure, puts nothing on the line",
         ctx do
      reply = {:ok, %{reply: "Wrapping up now.", backend_usage: nil}}

      for {reason, answer} <- [
            done: reply,
            done: {:error, :boom},
            needs_owner: reply,
            cannot_proceed: {:error, :boom}
          ] do
        assert finish_then_answer_says(ctx, reason, answer) == [], "#{reason} said something"
      end
    end

    test "a finish stops the turn's own timeout: the call ends as finished", ctx do
      call = live!(ctx)
      request = running!(call, "del_1")
      quiet!(ctx, call)

      assert :ok =
               CallControls.finish(call.id, request.handle, :cannot_proceed, nil,
                 registry: ctx.registry
               )

      report = hung_up_and_closed!(call, 33)
      assert report.failure_reason == "cannot_proceed"
      refute_received {:said, "del_1", _timeout_line}
    end

    test "refusals, each in its own class", ctx do
      call = live!(ctx)
      request = running!(call, "del_1")
      opts = [registry: ctx.registry]

      assert {:error, :invalid_reason} =
               CallControls.finish(call.id, request.handle, :hold_on, nil, opts)

      assert {:error, :invalid_note} =
               CallControls.finish(call.id, request.handle, :done, <<255>>, opts)

      # The tool refuses a long note (`Tools.PhoneCallEnd`); the control trusts
      # its caller to have, and refuses one rather than cutting it.
      too_long = String.duplicate("é", div(Limits.max_finish_note_bytes(), 2) + 1)

      assert {:error, :invalid_note} =
               CallControls.finish(call.id, request.handle, :done, too_long, opts)

      assert {:error, :unknown_call} =
               CallControls.finish("pc_0123456789ab", request.handle, :done, nil, opts)

      assert {:error, :bad_handle} = CallControls.finish(call.id, "forged", :done, nil, opts)
      assert :ok = CallControls.finish(call.id, request.handle, :done, nil, opts)

      # The finish stopped the turn that asked: its handle is spent.
      assert {:error, :stale_handle} =
               CallControls.finish(call.id, request.handle, :done, nil, opts)
    end
  end

  # --- the voice's own finish ----------------------------------------------------------
  #
  # On an engine whose voice ends a call (the transport's `finish` event): taken
  # as a backend turn's finish is, with no note and no finishing turn, and the
  # hangup does not wait for speech, which the transport sends only once played.

  defp voice_finish!(call, reason),
    do: event!(call, {:finish, %{reason: reason, event_id: nil}})

  describe "the voice's finish" do
    test "ends the call at once, with no wait for speech the transport says was played", ctx do
      # The opening was just said, so by the worker's clock the voice is
      # still speaking: a backend turn's finish would wait for it.
      call = live!(ctx)
      voice_finish!(call, :done)

      assert_receive {:hangup, _task, @session}
      refute_received {:scheduled, {:phone_call_timer, :speech, _token}, _ms}

      report = hung_up_and_closed_after_hangup!(call, 61)
      assert_receive {:extract, _entries, %{answered: true, end_reason: :hangup}, _opts}
      assert report.status == "ended"
      assert is_nil(report.failure_reason)
      # The voice's finish carries no note.
      assert is_nil(report.outcome_facts)
    end

    test "each of the call's reasons ends it as a backend turn's finish would", ctx do
      for {reason, end_reason, failure} <- [
            {:needs_owner, :hangup, nil},
            {:cannot_proceed, :hangup, "cannot_proceed"},
            {:voicemail, :voicemail, nil}
          ] do
        call = live!(ctx)
        voice_finish!(call, reason)

        assert_receive {:hangup, _task, @session}
        report = hung_up_and_closed_after_hangup!(call, 7)
        assert_receive {:extract, _entries, %{end_reason: ^end_reason}, _opts}
        assert report.failure_reason == failure, inspect(reason)
        {:ok, _row} = Ledger.terminalize(call.id, "ended", %{ended_at: @t0}, server: ctx.repo)
      end
    end

    test "stops every backend turn running, since no turn asked for it", ctx do
      call = live!(ctx)
      running!(call, "del_1")
      voice_finish!(call, :done)

      assert_receive {:delegate_cancel, _call_id, "del_1"}
      assert_receive {:hangup, _task, @session}
      report = hung_up_and_closed_after_hangup!(call, 12)
      assert report.backend_usage == %{"turns" => 1, "turns_unmeasured" => 1}
    end

    test "is acted on only while the call is live and not already ending", ctx do
      call = ctx |> start!() |> created!()
      voice_finish!(call, :done)
      sync!(call)
      refute_received {:hangup, _task, _session}

      attached!(call)
      event!(call, {:answered, %{session_id: @session, event_id: "evt_answered"}})
      quiet!(ctx, call)
      Call.cancel(call.pid, :owner)
      assert_receive {:hangup, _task, @session}

      voice_finish!(call, :cannot_proceed)
      report = hung_up_and_closed_after_hangup!(call, 3)
      assert report.failure_reason == "cancelled_by_owner"
      refute_received {:hangup, _task, _session}
    end

    test "a finish with any other reason is malformed: logged by its kind, never acted on",
         ctx do
      call = live!(ctx)

      log =
        capture_log(fn ->
          voice_finish!(call, :hold_on)
          event!(call, {:finish, %{reason: "Calloway Bistro said goodbye", event_id: nil}})
          event!(call, {:finish, :done})
          sync!(call)
        end)

      assert log =~ "malformed finish event not acted on"
      refute log =~ "Calloway"
      refute_received {:hangup, _task, _session}
      assert sync!(call).ending == nil

      quiet!(ctx, call)
      Call.cancel(call.pid, :owner)
      hung_up_and_closed!(call, 2)
    end
  end

  # --- ending -------------------------------------------------------------------------------

  describe "ending" do
    test "a reply still being spoken gets a bounded wait, then the hangup goes regardless", ctx do
      call = live!(ctx)
      Call.cancel(call.pid, :owner)

      # The clock never moves: the voice never goes quiet.
      for _check <- 1..5 do
        fire!(call, :speech)
        sync!(call)
        refute_received {:hangup, _task, _session}
      end

      fire!(call, :speech)
      sync!(call)
      assert row!(ctx, call.id).status == "closing"
      hung_up_and_closed!(call, 4)
    end

    test "no session.closed within the drain: closure unconfirmed, usage incomplete", ctx do
      call = live!(ctx)
      usage!(call, 30.0)
      quiet!(ctx, call)
      Call.cancel(call.pid, :owner)

      assert_receive {:hangup, _task, @session}
      fire!(call, :drain)
      sideband = call.sideband
      assert_receive {:closed_by_worker, ^sideband}

      report = ended!(call)
      assert report.status == "closure_unconfirmed"
      assert report.usage_state == "incomplete"
      assert report.voice_seconds == 30
      assert report.failure_reason == "cancelled_by_owner"
      refute_received {:hangup, _task, _session}
    end

    # A hangup that did not end the call and did not prove it over is asked
    # again, on each engine's own answers: the next request only once the one
    # before has answered, each counted on the row first.
    for {engine, label, answer} <- [
          {:gpt_live, "refused",
           {:rejected, 400, %{message: "Session is not active.", code: nil, type: nil}}},
          {:gpt_live, "with no answer in time", {:unknown, {:transport, :timeout}}},
          {:grok, "with no answer from its bridge", {:unknown, :bridge_timeout}},
          {:grok, "by a bridge that went down", {:unknown, {:bridge_down, :killed}}}
        ] do
      @again {engine, answer}
      test "on #{engine}, a hangup answered #{label} is sent again, and the next ends the call",
           ctx do
        {engine, answer} = @again
        Fakes.script(:hangup, :wait)
        call = live!(ctx, engine(engine))
        quiet!(ctx, call)
        Call.cancel(call.pid, :owner)

        # The first is in flight: nothing else goes out meanwhile.
        assert_receive {:hangup, first, @session}
        sync!(call)
        refute_received {:scheduled, {:phone_call_timer, :hangup_resend, _token}, _ms}

        Fakes.advance_clock!(ctx.clock, call.pid, 15_000)
        Fakes.answer(first, {:error, answer})
        resend = latest_timer!(:hangup_resend)
        sync!(call)
        refute_received {:hangup, _task, _session}
        assert row!(ctx, call.id).cleanup_attempts == 1

        send(call.pid, resend)
        assert_receive {:hangup, second, @session}
        Fakes.answer(second, {:ok, :accepted})

        report = hung_up_and_closed_after_hangup!(call, 6)
        assert report.status == "ended"
        assert report.failure_reason == "cancelled_by_owner"
        assert row!(ctx, call.id).cleanup_attempts == 2
        refute_received {:hangup, _task, _session}
      end
    end

    # Each request counted first: the session's cap in all, whatever became of
    # each, then none, and the call's connection is closed at the drain's end.
    # Grok's own answers are taken alike, and so is a wiring that refuses every
    # request the same way.
    for {engine, label, answers} <- [
          {:gpt_live, "refused each time",
           List.duplicate(
             {:rejected, 400, %{message: "Session is not active.", code: nil, type: nil}},
             3
           )},
          {:grok, "unanswered or gone each time",
           [
             {:unknown, :bridge_timeout},
             {:unknown, {:bridge_down, :killed}},
             {:unknown, :bridge_timeout}
           ]},
          {:grok, "refused by its wiring each time", List.duplicate({:not_sent, :test_build}, 3)}
        ] do
      @spent {engine, answers}
      test "on #{engine}, hangups #{label}: the cap's requests, then none, and the connection " <>
             "closed",
           ctx do
        {engine, answers} = @spent
        Fakes.script(:hangup, {:sequence, Enum.map(answers, &{:error, &1})})
        call = live!(ctx, engine(engine))
        quiet!(ctx, call)

        {report, _log} =
          with_log(fn ->
            Call.cancel(call.pid, :owner)
            assert_receive {:hangup, _task, @session}

            for _next <- 2..Limits.max_hangup_requests() do
              fire!(call, :hangup_resend)
              assert_receive {:hangup, _task, @session}
            end

            fire!(call, :hangup_resend)
            fire!(call, :drain)
            sideband = call.sideband
            assert_receive {:closed_by_worker, ^sideband}
            ended!(call)
          end)

        assert report.status == "closure_unconfirmed"
        assert report.failure_reason =~ "cancelled_by_owner; hangup "
        refute report.failure_reason =~ "cap_reached"
        refute_received {:hangup, _task, _session}
        assert row!(ctx, call.id).cleanup_attempts == Limits.max_hangup_requests()
      end
    end

    test "a refused hangup's own words are kept in the record", ctx do
      vendor = %{message: "Session is not active.", code: nil, type: nil}
      Fakes.script(:hangup, {:result, {:error, {:rejected, 400, vendor}}})
      call = live!(ctx, %{}, &consume!(ctx, &1, :cleanup_attempts, 2))
      quiet!(ctx, call)

      {report, _log} =
        with_log(fn ->
          Call.cancel(call.pid, :owner)
          assert_receive {:hangup, _task, @session}
          fire!(call, :hangup_resend)
          fire!(call, :drain)
          ended!(call)
        end)

      assert report.status == "closure_unconfirmed"
      assert report.failure_reason =~ "hangup rejected, HTTP 400: Session is not active."
      refute_received {:hangup, _task, _session}
    end

    # The words kept are the last answer's: a hangup taken after one that
    # failed leaves no failure of the first behind it, even when the call's
    # close then never comes.
    test "a hangup taken after a refused one leaves no failure words, the close never coming",
         ctx do
      vendor = %{message: "Session is not active.", code: nil, type: nil}
      Fakes.script(:hangup, {:sequence, [{:error, {:rejected, 400, vendor}}, {:ok, :accepted}]})
      call = live!(ctx)
      quiet!(ctx, call)
      Call.cancel(call.pid, :owner)

      assert_receive {:hangup, _first, @session}
      fire!(call, :hangup_resend)
      assert_receive {:hangup, _second, @session}
      fire!(call, :drain)

      report = ended!(call)
      assert report.status == "closure_unconfirmed"
      assert report.failure_reason == "cancelled_by_owner"
      refute_received {:hangup, _task, _session}
      assert row!(ctx, call.id).cleanup_attempts == 2
    end

    # A transport that answers outside the seam has a defect. The worker that
    # holds the call reads the answer as unknown and goes on, as after any
    # hangup whose end it does not know: it is never the worker's crash.
    for {label, answer, kept} <- [
          {"an error of none of the seam's kinds", {:error, :timeout}, "{:error, :timeout}"},
          {"what only a cleanup answers", :ok, ":ok"}
        ] do
      @outside {answer, kept}
      test "a hangup answered #{label} is an unknown answer: kept, asked again to the cap, " <>
             "and the call still reports",
           ctx do
        {answer, kept} = @outside
        Fakes.script(:hangup, {:result, answer})
        call = live!(ctx)
        quiet!(ctx, call)

        {report, log} =
          with_log(fn ->
            Call.cancel(call.pid, :owner)

            for _request <- 2..Limits.max_hangup_requests() do
              assert_receive {:hangup, _task, @session}
              send(call.pid, latest_timer!(:hangup_resend))
            end

            assert_receive {:hangup, _task, @session}
            fire!(call, :hangup_resend)
            fire!(call, :drain)
            ended!(call)
          end)

        assert report.status == "closure_unconfirmed"

        assert report.failure_reason ==
                 "cancelled_by_owner; hangup {:unknown, {:unexpected_answer, #{kept}}}"

        assert log =~ "outside the transport seam"
        refute_received {:hangup, _task, _session}
        assert row!(ctx, call.id).cleanup_attempts == Limits.max_hangup_requests()
      end
    end

    for engine <- [:gpt_live, :grok] do
      @engine engine
      test "on #{engine}, a hangup the provider accepted is not sent again, and the " <>
             "connection is closed at the drain's end",
           ctx do
        call = live!(ctx, engine(@engine))
        quiet!(ctx, call)
        Call.cancel(call.pid, :owner)

        assert_receive {:hangup, _task, @session}
        fire!(call, :drain)
        sideband = call.sideband
        assert_receive {:closed_by_worker, ^sideband}

        report = ended!(call)
        assert report.status == "closure_unconfirmed"
        assert report.failure_reason == "cancelled_by_owner"
        refute_received {:scheduled, {:phone_call_timer, :hangup_resend, _token}, _ms}
        refute_received {:hangup, _task, _session}
        assert row!(ctx, call.id).cleanup_attempts == 1
      end
    end

    test "the call's close arriving between two tries ends them", ctx do
      vendor = %{message: "The service is unavailable.", code: nil, type: nil}
      Fakes.script(:hangup, {:result, {:error, {:rejected, 503, vendor}}})
      call = live!(ctx)
      quiet!(ctx, call)
      Call.cancel(call.pid, :owner)

      assert_receive {:hangup, _task, @session}
      _resend = latest_timer!(:hangup_resend)
      closed!(call, 14)

      report = ended!(call)
      assert report.status == "ended"
      assert report.voice_seconds == 14
      assert report.failure_reason == "cancelled_by_owner"
      refute_received {:hangup, _task, _session}
      assert row!(ctx, call.id).cleanup_attempts == 1
    end

    test "the session's cleanup attempts spent: no hangup request at all", ctx do
      call = live!(ctx, %{}, &consume!(ctx, &1, :cleanup_attempts, 3))
      quiet!(ctx, call)

      capture_log(fn ->
        Call.cancel(call.pid, :owner)
        fire!(call, :drain)
        assert ended!(call).status == "closure_unconfirmed"
      end)

      refute_received {:hangup, _task, _session}
    end

    test "a hangup with no answer by its watchdog is stopped, then drained", ctx do
      Fakes.script(:hangup, :wait)
      call = live!(ctx)
      quiet!(ctx, call)
      Call.cancel(call.pid, :owner)

      assert_receive {:hangup, task, @session}
      task_ref = monitored!(task)
      # The watchdog fires at its own wait, which spends the window.
      Fakes.advance_clock!(ctx.clock, call.pid, Limits.hangup_wait_ms())
      fire!(call, :hangup_watchdog)
      assert_receive {:DOWN, ^task_ref, :process, ^task, :killed}
      assert_receive {:scheduled, {:phone_call_timer, :drain, _token}, 5_000}
      refute_received {:scheduled, {:phone_call_timer, :hangup_resend, _token}, _ms}

      closed!(call, 12)
      assert ended!(call).status == "ended"
    end

    test "session.closed while the hangup is in flight ends at once; nothing is sent again",
         ctx do
      Fakes.script(:hangup, :wait)
      call = live!(ctx)
      quiet!(ctx, call)
      Call.cancel(call.pid, :owner)

      assert_receive {:hangup, task, @session}
      task_ref = monitored!(task)
      closed!(call, 18)

      report = ended!(call)
      assert report.status == "ended"
      assert report.voice_seconds == 18
      assert_receive {:DOWN, ^task_ref, :process, ^task, _reason}
      refute_received {:hangup, _task, _session}
    end

    test "a stuck stop of the running turn never holds up the hangup, and ends with the call",
         ctx do
      Fakes.script(:delegate_cancel, :wait)
      call = live!(ctx)
      running!(call, "del_1")
      quiet!(ctx, call)
      :ok = Call.cancel(call.pid, :owner)

      assert_receive {:delegate_cancel_from, stopper}
      stopper_ref = monitored!(stopper)
      assert_receive {:hangup, _task, @session}

      assert hung_up_and_closed_after_hangup!(call, 9).status == "ended"
      assert_receive {:DOWN, ^stopper_ref, :process, ^stopper, _reason}
    end

    test "a hangup that provably never left is sent again, spaced, inside the window", ctx do
      not_sent = {:error, {:not_sent, {:transport, :econnrefused}}}
      Fakes.script(:hangup, {:sequence, [not_sent, {:ok, :accepted}]})
      call = live!(ctx)
      quiet!(ctx, call)
      Call.cancel(call.pid, :owner)

      assert_receive {:hangup, _task, @session}
      assert_receive {:scheduled, {:phone_call_timer, :hangup_resend, _token} = resend, 2_000}
      sync!(call)
      refute_received {:hangup, _task, _session}
      send(call.pid, resend)

      assert_receive {:hangup, _task, @session}
      assert hung_up_and_closed_after_hangup!(call, 6).status == "ended"
      assert row!(ctx, call.id).cleanup_attempts == 2
      refute_received {:hangup, _task, _session}
    end

    test "a hangup that never left is not sent again past the window", ctx do
      Fakes.script(:hangup, :wait)
      call = live!(ctx)
      quiet!(ctx, call)
      Call.cancel(call.pid, :owner)
      assert_receive {:hangup, task, @session}

      Fakes.advance_clock!(ctx.clock, call.pid, 29_000)
      Fakes.answer(task, {:error, {:not_sent, {:transport, :nxdomain}}})
      fire!(call, :drain)

      assert ended!(call).status == "closure_unconfirmed"
      refute_received {:scheduled, {:phone_call_timer, :hangup_resend, _token}, _ms}
      refute_received {:hangup, _task, _session}
    end

    test "a hangup that never left is not sent again past the cleanup cap", ctx do
      Fakes.script(:hangup, {:result, {:error, {:not_sent, {:transport, :econnrefused}}}})
      call = live!(ctx, %{}, &consume!(ctx, &1, :cleanup_attempts, 2))
      quiet!(ctx, call)

      capture_log(fn ->
        Call.cancel(call.pid, :owner)
        assert_receive {:hangup, _task, @session}
        fire!(call, :hangup_resend)
        fire!(call, :drain)
        assert ended!(call).status == "closure_unconfirmed"
      end)

      refute_received {:hangup, _task, _session}
      assert row!(ctx, call.id).cleanup_attempts == 3
    end

    # A count the store refused or did not answer sends nothing, and is tried
    # again on the same spacing, as a request that never left.
    for engine <- [:gpt_live, :grok] do
      @engine engine
      test "on #{engine}, a hangup whose count the store does not answer is counted and sent " <>
             "on the next try",
           ctx do
        Fakes.script(
          {:ledger, {:consume, :cleanup_attempts}},
          {:sequence, [{:result, {:error, :timeout}}, :real]}
        )

        call = live!(ctx, engine(@engine))
        quiet!(ctx, call)

        capture_log(fn ->
          Call.cancel(call.pid, :owner)
          resend = latest_timer!(:hangup_resend)
          sync!(call)
          refute_received {:hangup, _task, _session}
          assert row!(ctx, call.id).cleanup_attempts == 0
          send(call.pid, resend)
        end)

        assert_receive {:hangup, _task, @session}
        assert hung_up_and_closed_after_hangup!(call, 8).status == "ended"
        assert row!(ctx, call.id).cleanup_attempts == 1
        refute_received {:hangup, _task, _session}
      end
    end
  end

  # --- the engine stopping --------------------------------------------------------------

  describe "an engine stop in the ending tail" do
    test "during the wait for speech: hung up at once, nothing read, said so", ctx do
      call = live!(ctx)
      fire!(call, :deadline)
      assert_receive {:scheduled, {:phone_call_timer, :speech, _token}, 1_500}

      :ok = Call.cancel(call.pid, :shutdown)
      assert_receive {:hangup, _task, @session}
      report = hung_up_and_closed_after_hangup!(call, 40)

      assert report.status == "ended"
      assert report.outcome == "unknown"
      assert report.outcome_facts["reason"] == "not_read"
      assert report.failure_reason == "call_deadline_reached; engine_stopped"
      refute_received {:extract, _entries, _facts, _opts}
    end

    test "while its outcome is read: the reading is abandoned and the report goes at once",
         ctx do
      Fakes.script(:extract, :wait)
      call = live!(ctx)
      closed!(call, 33, "remote_hangup")
      assert_receive {:extract, _entries, _facts, _opts}

      :ok = Call.cancel(call.pid, :shutdown)
      report = ended!(call)
      assert report.status == "ended"
      assert report.voice_seconds == 33
      assert report.outcome == "unknown"
      assert report.outcome_facts["reason"] == "not_read"
      assert report.failure_reason == "engine_stopped"
    end

    test "with a hangup outstanding: only the stop's own hangup wait is left", ctx do
      Fakes.script(:hangup, :wait)
      call = live!(ctx)
      quiet!(ctx, call)
      :ok = Call.cancel(call.pid, :owner)
      assert_receive {:hangup, _task, @session}
      assert_receive {:scheduled, {:phone_call_timer, :hangup_watchdog, _token}, 30_000}

      :ok = Call.cancel(call.pid, :shutdown)
      assert_receive {:scheduled, {:phone_call_timer, :hangup_watchdog, _token}, 3_000}
    end

    test "an owner stop or the off switch in the tail changes nothing", ctx do
      call = live!(ctx)
      fire!(call, :deadline)
      assert_receive {:scheduled, {:phone_call_timer, :speech, _token}, 1_500}

      :ok = Call.cancel(call.pid, :owner)
      :ok = Call.cancel(call.pid, :disabled)
      sync!(call)
      refute_received {:hangup, _task, _session}
    end
  end

  # In the engine's stop every hangup request of the call shares one wait,
  # `Limits.shutdown_hangup_wait_ms/0` from the first try, so the call's end
  # fits the stop's drain whatever its hangups answer: a further request is
  # waited for only what is left of it, and none is sent once less than
  # `Limits.shutdown_hangup_min_wait_ms/0` would be left. Each engine's own
  # failure is taken alike.
  describe "the hangups of an engine stop" do
    @stop_failures %{
      gpt_live: {:rejected, 503, %{message: "The service is unavailable.", code: nil, type: nil}},
      grok: {:unknown, {:bridge_down, :killed}}
    }
    @stop_words %{
      gpt_live: "rejected, HTTP 503: The service is unavailable.",
      grok: "{:unknown, {:bridge_down, :killed}}"
    }

    # The stop begins the call's end, and its first hangup is in flight.
    defp stopping!(ctx, engine) do
      Fakes.script(:hangup, :wait)
      call = live!(ctx, engine(engine))
      quiet!(ctx, call)
      :ok = Call.cancel(call.pid, :shutdown)
      assert_receive {:hangup, first, @session}
      assert_receive {:scheduled, {:phone_call_timer, :hangup_watchdog, _token}, wait}
      assert wait == Limits.shutdown_hangup_wait_ms()
      {call, first}
    end

    # The first hangup fails `ms` after it was asked.
    defp fails_after!(ctx, call, task, engine, ms) do
      if ms > 0, do: Fakes.advance_clock!(ctx.clock, call.pid, ms)
      Fakes.answer(task, {:error, Map.fetch!(@stop_failures, engine)})
    end

    for engine <- [:gpt_live, :grok], {failed_at, left} <- [{0, 1_000}, {500, 500}] do
      @repeat {engine, failed_at, left}
      test "on #{engine}, one that fails #{failed_at} ms in is asked once more, and waited " <>
             "for only the #{left} ms left",
           ctx do
        {engine, failed_at, left} = @repeat
        {call, first} = stopping!(ctx, engine)
        fails_after!(ctx, call, first, engine, failed_at)

        assert_receive {:scheduled, {:phone_call_timer, :hangup_resend, _token} = resend, spacing}
        assert spacing == Limits.hangup_resend_spacing_ms()
        Fakes.advance_clock!(ctx.clock, call.pid, spacing)
        send(call.pid, resend)

        assert_receive {:hangup, second, @session}

        assert_receive {:scheduled, {:phone_call_timer, :hangup_watchdog, _token} = watchdog,
                        ^left}

        assert failed_at + spacing + left == Limits.shutdown_hangup_wait_ms()

        # Unanswered, it is stopped when the stop's one wait has run out.
        Fakes.advance_clock!(ctx.clock, call.pid, left)
        ref = monitored!(second)
        send(call.pid, watchdog)
        assert_receive {:DOWN, ^ref, :process, ^second, :killed}
        assert_receive {:scheduled, {:phone_call_timer, :drain, _token} = drain, 5_000}
        send(call.pid, drain)

        report = ended!(call)
        assert report.status == "closure_unconfirmed"

        assert report.failure_reason ==
                 "engine_stopped; hangup {:unknown, {:hangup_stopped, :watchdog}}"

        refute_received {:hangup, _task, _session}
        refute_received {:scheduled, {:phone_call_timer, :hangup_resend, _token}, _ms}
        assert row!(ctx, call.id).cleanup_attempts == 2
      end
    end

    for engine <- [:gpt_live, :grok] do
      @engine engine
      test "on #{engine}, the one more it asks for can still end the call inside the stop's wait",
           ctx do
        {call, first} = stopping!(ctx, @engine)
        fails_after!(ctx, call, first, @engine, 0)
        resend = latest_timer!(:hangup_resend)
        Fakes.advance_clock!(ctx.clock, call.pid, Limits.hangup_resend_spacing_ms())
        send(call.pid, resend)

        assert_receive {:hangup, second, @session}
        Fakes.answer(second, {:ok, :accepted})
        assert_receive {:scheduled, {:phone_call_timer, :drain, _token}, 5_000}
        closed!(call, 21)

        report = ended!(call)
        assert report.status == "ended"
        assert report.failure_reason == "engine_stopped"
        assert row!(ctx, call.id).cleanup_attempts == 2
      end
    end

    # Too little would be left for another request to answer in: none is
    # sent, and the call goes to its drain as it does when the wait runs out.
    for engine <- [:gpt_live, :grok], failed_at <- [501, 1_000] do
      @late {engine, failed_at}
      test "on #{engine}, one that fails #{failed_at} ms in is followed by none, and the call " <>
             "ends inside the stop's budget",
           ctx do
        {engine, failed_at} = @late
        {call, first} = stopping!(ctx, engine)
        fails_after!(ctx, call, first, engine, failed_at)

        assert_receive {:scheduled, {:phone_call_timer, :drain, _token} = drain, drain_ms}
        assert drain_ms == Limits.terminal_drain_ms()
        refute_received {:scheduled, {:phone_call_timer, :hangup_resend, _token}, _ms}
        assert failed_at + drain_ms + 1_000 <= Limits.shutdown_drain_ms()
        send(call.pid, drain)

        report = ended!(call)
        assert report.status == "closure_unconfirmed"

        assert report.failure_reason ==
                 "engine_stopped; hangup " <> Map.fetch!(@stop_words, engine)

        refute_received {:hangup, _task, _session}
        assert row!(ctx, call.id).cleanup_attempts == 1
      end
    end

    test "a further try that comes due with too little left is neither counted nor sent", ctx do
      {call, first} = stopping!(ctx, :gpt_live)
      fails_after!(ctx, call, first, :gpt_live, 0)
      resend = latest_timer!(:hangup_resend)

      # Its timer comes late: less than a request is worth sending for is left.
      late = Limits.shutdown_hangup_wait_ms() - Limits.shutdown_hangup_min_wait_ms() + 1
      Fakes.advance_clock!(ctx.clock, call.pid, late)
      send(call.pid, resend)

      assert_receive {:scheduled, {:phone_call_timer, :drain, _token} = drain, 5_000}
      send(call.pid, drain)
      report = ended!(call)
      assert report.status == "closure_unconfirmed"
      assert report.failure_reason == "engine_stopped; hangup " <> @stop_words.gpt_live
      refute_received {:hangup, _task, _session}
      assert row!(ctx, call.id).cleanup_attempts == 1
    end

    # The end began before the stop: the request outstanding keeps the stop's
    # own wait, and one after it only what is left from the call's first.
    test "a hangup outstanding when the stop comes: one after it gets what is left from the " <>
           "first",
         ctx do
      Fakes.script(:hangup, :wait)
      call = live!(ctx)
      quiet!(ctx, call)
      :ok = Call.cancel(call.pid, :owner)
      assert_receive {:hangup, first, @session}
      assert_receive {:scheduled, {:phone_call_timer, :hangup_watchdog, _token}, 30_000}

      Fakes.advance_clock!(ctx.clock, call.pid, 200)
      :ok = Call.cancel(call.pid, :shutdown)
      assert_receive {:scheduled, {:phone_call_timer, :hangup_watchdog, _token}, 3_000}
      fails_after!(ctx, call, first, :gpt_live, 100)

      resend = latest_timer!(:hangup_resend)
      Fakes.advance_clock!(ctx.clock, call.pid, Limits.hangup_resend_spacing_ms())
      send(call.pid, resend)
      assert_receive {:hangup, _second, @session}
      assert_receive {:scheduled, {:phone_call_timer, :hangup_watchdog, _token}, 700}
    end

    # The stop's wait is counted from the call's first try, one whose count
    # the store did not take included: the request after it gets what is
    # left, though it is the first to leave.
    test "a first try the store did not count: the request after it gets what is left", ctx do
      Fakes.script(
        {:ledger, {:consume, :cleanup_attempts}},
        {:sequence, [{:result, {:error, :timeout}}, :real]}
      )

      call = live!(ctx)
      quiet!(ctx, call)

      capture_log(fn ->
        :ok = Call.cancel(call.pid, :shutdown)
        resend = latest_timer!(:hangup_resend)
        Fakes.advance_clock!(ctx.clock, call.pid, Limits.hangup_resend_spacing_ms())
        send(call.pid, resend)
      end)

      assert_receive {:hangup, _task, @session}
      assert_receive {:scheduled, {:phone_call_timer, :hangup_watchdog, _token}, 1_000}
      fire!(call, :drain)
      assert ended!(call).status == "closure_unconfirmed"
      assert row!(ctx, call.id).cleanup_attempts == 1
    end

    test "the stop coming between two tries drops the next", ctx do
      Fakes.script(:hangup, {:result, {:error, @stop_failures.gpt_live}})
      call = live!(ctx)
      quiet!(ctx, call)
      :ok = Call.cancel(call.pid, :owner)
      assert_receive {:hangup, _first, @session}
      resend = latest_timer!(:hangup_resend)

      :ok = Call.cancel(call.pid, :shutdown)
      assert_receive {:scheduled, {:phone_call_timer, :drain, _token} = drain, 5_000}
      send(call.pid, resend)
      send(call.pid, drain)

      report = ended!(call)
      assert report.status == "closure_unconfirmed"

      assert report.failure_reason ==
               "cancelled_by_owner; engine_stopped; hangup " <> @stop_words.gpt_live

      refute_received {:hangup, _task, _session}
      assert row!(ctx, call.id).cleanup_attempts == 1
    end
  end

  # --- the ledger stalling ------------------------------------------------------------

  describe "a ledger write that times out" do
    test "for progress or usage is logged once per call, and the call goes on", ctx do
      Fakes.script({:ledger, :advance}, {:result, {:error, :timeout}})
      Fakes.script({:ledger, :record_usage}, {:result, {:error, :timeout}})

      log =
        capture_log(fn ->
          call = live!(ctx)
          usage!(call, 10.0)
          usage!(call, 20.0)
          quiet!(ctx, call)
          Call.cancel(call.pid, :owner)
          report = hung_up_and_closed!(call, 25)
          assert report.status == "ended"
        end)

      assert length(String.split(log, "advance not recorded")) == 2
      assert length(String.split(log, "usage not recorded")) == 2
    end
  end

  # --- what a crash or a status read can print ------------------------------------------

  describe "its printed status" do
    test "carries no transcript, brief, opening, reply, handle or credential", ctx do
      call = live!(ctx)
      request = running!(call, "del_1")
      said!(call, :remote, "The account ends in 441763905528.")
      _press = press(ctx, call, request.handle, "9")
      assert_receive {:dtmf, "9", _event_id}
      sync!(call)

      # The number is long: a status prints the call's random id and process numbers
      # too, and one of those can hold any four digits.
      secrets = [
        request.handle,
        "441763905528",
        "+12125550101",
        "Calloway",
        "Open the call",
        "sk-invented-phone-key",
        "invented-trunk-secret"
      ]

      printed = inspect(:sys.get_status(call.pid), limit: :infinity, printable_limit: :infinity)
      for secret <- secrets, do: refute(printed =~ secret, "status printed #{secret}")

      handled = [
        {:phone_call_delegation, call.id, "del_1",
         {:ok, %{reply: "The account ends in 441763905528.", backend_usage: nil}}},
        {:phone_call_transport, call.sideband,
         {:event,
          {:transcript,
           %{
             speaker: :remote,
             text: "It ends 441763905528",
             start_ms: 1,
             end_ms: 2,
             event_id: nil
           }}}},
        {:press_keys, request.handle, "441763905528"},
        {:finish, request.handle, :done, "Calloway 441763905528"},
        {:DOWN, make_ref(), :process, self(),
         {:function_clause, [{Call, :extract, ["+12125550101", "It ends 441763905528"], []}]}}
      ]

      # What `format_status/1` hands on carries none of them in its very bytes,
      # however a consumer prints it.
      for message <- handled do
        status = Call.format_status(%{state: :sys.get_state(call.pid), message: message})
        bytes = :erlang.term_to_binary(status)

        for secret <- secrets,
            do: assert(:binary.match(bytes, secret) == :nomatch, "#{inspect(elem(message, 0))}")
      end

      held = :erlang.term_to_binary(:sys.get_state(call.pid))
      assert :binary.match(held, "invented-trunk-secret") == :nomatch
      assert :binary.match(held, "sk-invented-phone-key") == :nomatch
      assert {:error, :unknown_request} = GenServer.call(call.pid, :not_a_request)

      # A fragment with no text fails a clause that takes the whole state, so
      # the crash's stack frame carries the state as an argument.
      pid = call.pid

      log =
        capture_log(fn ->
          sideband!(call, {:event, {:transcript, %{speaker: :remote}}})
          assert_receive {:EXIT, ^pid, _reason}
        end)

      assert log =~ "terminating"
      for secret <- secrets, do: refute(log =~ secret, "the crash report printed #{secret}")
    end
  end

  # --- cancel -------------------------------------------------------------------------------

  describe "cancel/2" do
    test "a create in flight cannot be retracted: its session is only closed", ctx do
      call = start!(ctx)
      {task, _request} = create!()
      :ok = Call.cancel(call.pid, :owner)
      sync!(call)
      refute_received {:hangup, _task, _session}

      Fakes.answer(task, {:ok, %{session_id: @session, http_status: 201, transport_type: "sip"}})
      assert_receive {:hangup, _task, @session}
      assert_receive {:extract, [], %{answered: false, end_reason: :cancelled}, _opts}

      report = ended!(call)
      assert report.status == "closure_unconfirmed"
      assert report.failure_reason == "cancelled_by_owner"
      assert row!(ctx, call.id).provider_session_id == @session
      refute_received {:attach, _sideband, _session, _key}
      refute_received {:create, _task, _request}
    end

    # An engine stop is never lost behind an earlier cancel: it always shortens
    # the end to fit the stop's drain.
    test "an engine stop after an owner's cancel during the create still takes effect", ctx do
      call = start!(ctx)
      {task, _request} = create!()
      :ok = Call.cancel(call.pid, :owner)
      :ok = Call.cancel(call.pid, :shutdown)
      sync!(call)

      Fakes.answer(task, {:ok, %{session_id: @session, http_status: 201, transport_type: "sip"}})
      assert_receive {:hangup, _task, @session}
      assert_receive {:scheduled, {:phone_call_timer, :hangup_watchdog, _token}, 3_000}

      report = ended!(call)
      assert report.failure_reason == "engine_stopped"
      assert report.outcome_facts["reason"] == "not_read"
      refute_received {:extract, _entries, _facts, _opts}
      refute_received {:attach, _sideband, _session, _key}
    end

    test "a create in flight whose answer is lost stays unknown after the switch", ctx do
      call = start!(ctx)
      {task, _request} = create!()
      :ok = Call.cancel(call.pid, :disabled)
      Fakes.answer(task, {:error, {:unknown, {:transport, :closed}}})

      assert ended!(call).status == "dispatch_unknown"
      refute_received {:hangup, _task, _session}
      refute_received {:create, _task, _request}
    end

    test "the off switch on a live call stops its turn before the hangup", ctx do
      call = live!(ctx)
      _request = running!(call, "del_1")
      quiet!(ctx, call)
      :ok = Call.cancel(call.pid, :disabled)

      assert_receive {:hangup, _task, @session}
      assert Fakes.recorded() == [{:delegate_cancel, "del_1"}, {:hangup, @session}]

      report = hung_up_and_closed_after_hangup!(call, 22)
      assert report.failure_reason == "phone_calls_disabled"
      assert_receive {:extract, _entries, %{answered: true, end_reason: :cancelled}, _opts}
    end

    test "a second cancel, or one while ending, sends nothing more", ctx do
      call = live!(ctx)
      quiet!(ctx, call)
      :ok = Call.cancel(call.pid, :owner)
      :ok = Call.cancel(call.pid, :disabled)
      assert_receive {:hangup, _task, @session}
      :ok = Call.cancel(call.pid, :owner)

      report = hung_up_and_closed_after_hangup!(call, 5)
      assert report.failure_reason == "cancelled_by_owner"
      refute_received {:hangup, _task, _session}
    end
  end

  # A call whose turn finishes it with `reason`, then fails to answer (the
  # bridge withheld its reply): what was said on the call after the finish.
  # The row is ended afterwards so the next call in the same test is admitted.
  defp finish_then_answer_says(ctx, reason, answer) do
    call = live!(ctx)
    request = running!(call, "del_1")
    quiet!(ctx, call)
    :ok = CallControls.finish(call.id, request.handle, reason, nil, registry: ctx.registry)
    send(call.pid, {:phone_call_delegation, call.id, "del_1", answer})
    sync!(call)
    said = collect_said([])

    hung_up_and_closed!(call, 5)
    {:ok, _row} = Ledger.terminalize(call.id, "ended", %{ended_at: @t0}, server: ctx.repo)
    said
  end

  defp collect_said(said) do
    receive do
      {:said, id, text} -> collect_said([{id, text} | said])
    after
      0 -> Enum.reverse(said)
    end
  end

  defp hung_up_and_closed_after_hangup!(call, seconds) do
    assert_receive {:scheduled, {:phone_call_timer, :drain, _token}, 5_000}
    closed!(call, seconds)
    ended!(call)
  end

  # --- the outcome ---------------------------------------------------------------------------

  describe "the end report" do
    test "carries the reading's outcome, evidence and uncertainty", ctx do
      confirmed = %Outcome{
        outcome: :confirmed,
        facts: %{date: "2031-03-08", local_time: "19:30", timezone: "America/New_York"},
        excerpts: [%{speaker: :remote, text: "Booked for two.", start_ms: 1, end_ms: 2}],
        uncertainty: "No reference number was given."
      }

      Fakes.script(:extract, {:result, {:ok, confirmed}})
      call = live!(ctx)
      closed!(call, 95.0, "remote_hangup")

      report = ended!(call)
      assert report.status == "ended"
      assert report.outcome == "confirmed"
      assert report.outcome_facts["local_time"] == "19:30"
      assert [%{speaker: "recipient", text: "Booked for two."}] = report.evidence
      assert report.uncertainty == "No reference number was given."
      assert report.voice_seconds == 95
    end

    # The transcript dies with the worker: when the outcome was not read, the
    # last words each side said are what tells the owner whether anything was
    # agreed.
    test "a reading that crashed is logged by the crash's codes, never what was said", ctx do
      crash = fn _facts ->
        exit({:shutdown, {:function_clause, [{Outcome, :extract, ["a table at eight"], []}]}})
      end

      Fakes.script(:extract, {:by, crash})

      log =
        capture_log(fn ->
          call = live!(ctx)
          said!(call, :remote, "We have a table at eight.")
          closed!(call, 9, "remote_hangup")
          assert ended!(call).outcome_facts["reason"] == "extraction_crashed"
        end)

      assert log =~
               "outcome not read: {:error, {:extraction_stopped, {:shutdown, {:function_clause"

      assert log =~ ":extract, 1,"
      refute log =~ "table at eight"
    end

    test "an outcome that was not read keeps each side's last words as evidence", ctx do
      Fakes.script(:extract, :crash)

      capture_log(fn ->
        call = live!(ctx)
        said!(call, :remote, "We have a table at eight.")
        said!(call, :assistant, "Eight works for us.")
        said!(call, :remote, "Great.\nSee you then, goodbye.")
        closed!(call, 9, "remote_hangup")

        report = ended!(call)
        assert report.outcome == "unknown"
        assert report.outcome_facts["reason"] == "extraction_crashed"
        assert is_nil(report.uncertainty)

        assert report.evidence == [
                 %{speaker: "assistant", text: "Eight works for us"},
                 %{speaker: "recipient", text: "Great. See you then, goodbye"}
               ]
      end)
    end

    # A reading that failed inside the outcome reader (a timeout, a crash, a
    # provider error, a refusal, a malformed answer) comes back as an ordinary
    # outcome: it is still a result that was not read, and keeps the last words.
    test "a reading that failed inside the reader keeps the last words, its class kept", ctx do
      for {class, code} <- [
            timeout: "extraction_timeout",
            crashed: "extraction_crashed",
            provider_error: "extraction_provider_error",
            refused: "extraction_refused",
            malformed: "extraction_malformed"
          ] do
        failed = %Outcome{
          reason: String.to_existing_atom(code),
          extraction: {:failed, class, "the reader's own detail"}
        }

        Fakes.script(:extract, {:result, {:ok, failed}})
        call = live!(ctx)
        said!(call, :remote, "Yeah, that works.")
        said!(call, :assistant, "Thank you, goodbye.")
        closed!(call, 9, "remote_hangup")

        report = ended!(call)
        assert report.outcome == "unknown", code
        assert report.outcome_facts["reason"] == code

        assert report.evidence == [
                 %{speaker: "recipient", text: "Yeah, that works"},
                 %{speaker: "assistant", text: "Thank you, goodbye"}
               ],
               code

        {:ok, _row} = Ledger.terminalize(call.id, "ended", %{ended_at: @t0}, server: ctx.repo)
      end
    end

    test "a long closing turn keeps its end, within the ledger's excerpt bound", ctx do
      call = live!(ctx)
      words = Enum.map_join(1..200, " ", &"word#{&1}")
      said!(call, :remote, words)
      :ok = Call.cancel(call.pid, :shutdown)

      report = hung_up_and_closed!(call, 40)
      assert report.outcome_facts["reason"] == "not_read"
      assert [%{speaker: "recipient", text: text}] = report.evidence
      assert byte_size(text) <= Limits.max_excerpt_bytes()
      assert String.ends_with?(text, "word200")
      refute String.starts_with?(text, "word1 ")
    end

    test "a call where nobody said a word leaves no evidence", ctx do
      call = live!(ctx)
      :ok = Call.cancel(call.pid, :shutdown)

      report = hung_up_and_closed!(call, 2)
      assert report.evidence == []
      assert report.outcome_facts == %{"reason" => "not_read"}
    end

    test "a reading past its watchdog leaves the outcome unknown, said so", ctx do
      Fakes.script(:extract, :wait)

      capture_log(fn ->
        call = live!(ctx)
        closed!(call, 7, "remote_hangup")
        assert_receive {:extract, _entries, _facts, _opts}

        watchdog_ms = Limits.result_extraction_timeout_ms() + Limits.result_extraction_grace_ms()

        assert_receive {:scheduled, {:phone_call_timer, :extract_watchdog, _token} = watchdog,
                        ^watchdog_ms}

        send(call.pid, watchdog)

        report = ended!(call)
        assert report.outcome == "unknown"
        assert report.outcome_facts["reason"] == "extraction_timeout"
      end)
    end
  end
end
