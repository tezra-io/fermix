defmodule FermixCore.PhoneCalls.CallLifecycleTest do
  # The worker under the real Manager and subtree, and the subtree's boot
  # paths. async: false: the fakes report to a registered sink, the shim
  # reads its seams from the registered script, and the boot cases establish
  # and restore the phone-call app env. Nothing here can reach a network.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Application, as: CoreApplication
  alias FermixCore.Management.PhoneCalls, as: PhoneCallFacts
  alias FermixCore.Memory.Repo
  alias FermixCore.PhoneCalls.Brief
  alias FermixCore.PhoneCalls.Call
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Ledger
  alias FermixCore.PhoneCalls.Manager
  alias FermixCore.PhoneCalls.Outcome
  alias FermixCore.PhoneCalls.PhoneLeg
  alias FermixCore.PhoneCalls.Prompt
  alias FermixCore.PhoneCalls.Readiness
  alias FermixTestSupport.PhoneCallFakes, as: Fakes
  alias FermixTestSupport.TelemetryCapture

  # Every name, number and id here is invented.
  @t0 ~U[2031-03-04 15:00:00.000000Z]
  @session "sess_invented_7"
  @closers [[:fermix, :phone_call, :run_complete], [:fermix, :phone_call, :run_error]]

  # The real worker, started by the Manager with its own args plus the fakes.
  defmodule ShimCall do
    alias FermixCore.PhoneCalls.Call
    alias FermixTestSupport.PhoneCallFakes

    def start_link(args),
      do: Call.start_link(Map.merge(args, PhoneCallFakes.scripted(:seams, %{})))

    def cancel(pid, why), do: Call.cancel(pid, why)
    def prompt_version(_profile), do: "phone-test-1"
  end

  # The real worker with its telephone instructions' own version, so the row
  # the Manager admits is stamped as production stamps it.
  defmodule EngineShim do
    alias FermixCore.PhoneCalls.Call
    alias FermixTestSupport.PhoneCallFakes

    def start_link(args),
      do: Call.start_link(Map.merge(args, PhoneCallFakes.scripted(:seams, %{})))

    def cancel(pid, why), do: Call.cancel(pid, why)
    def prompt_version(profile), do: Call.prompt_version(profile)
  end

  # A finished call's report goes here, never into a gateway.
  defmodule SinkDispatcher do
    def dispatch(notice) do
      FermixTestSupport.PhoneCallFakes.notify({:dispatched, notice})
    end
  end

  setup do
    Process.flag(:trap_exit, true)
    Fakes.register_sink!()
    start_supervised!(Fakes.script_spec())
    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-phone-life-#{unique}.db")

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    saved = Application.fetch_env(:fermix_core, :phone_calls)
    Application.put_env(:fermix_core, :phone_calls, [])

    on_exit(fn ->
      case saved do
        {:ok, value} -> Application.put_env(:fermix_core, :phone_calls, value)
        :error -> Application.delete_env(:fermix_core, :phone_calls)
      end
    end)

    %{unique: unique, db_path: db_path, clock: :atomics.new(1, [])}
  end

  defp names(ctx) do
    %{
      supervisor: :"phone_life_sup_#{ctx.unique}",
      call_registry: :"phone_life_registry_#{ctx.unique}",
      handoff_supervisor: :"phone_life_handoff_#{ctx.unique}",
      manager: :"phone_life_manager_#{ctx.unique}",
      call_supervisor: :"phone_life_calls_#{ctx.unique}",
      delivery_worker: :"phone_life_delivery_#{ctx.unique}"
    }
  end

  defp repo!(ctx, enabled?) do
    repo = :"phone_life_repo_#{ctx.unique}"

    start_supervised!(
      {Repo, name: repo, enabled: enabled?, database_path: ctx.db_path},
      id: repo
    )

    repo
  end

  # The subtree with the shim worker; the Manager's own cleanup is a fake.
  defp subtree!(ctx, repo, overrides \\ []) do
    Fakes.script(:seams, Fakes.seams(ctx.clock))
    test = self()

    opts =
      Keyword.merge(
        [
          call_module: ShimCall,
          hangup: fn %{provider_session_id: session_id} ->
            send(test, {:manager_hangup, session_id})
            :ok
          end,
          names: names(ctx),
          repo: repo,
          readiness: fn -> :ready end,
          config: &Fakes.config/0,
          now_fn: fn -> @t0 end,
          continuation_dispatcher: SinkDispatcher,
          timer_enabled: false
        ],
        overrides
      )

    start_supervised!({FermixCore.PhoneCalls.Supervisor, opts})
    names(ctx)
  end

  defp request do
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

    %{
      brief: brief,
      brief_hash: Brief.hash(brief),
      request_id: "req-life-#{System.unique_integer([:positive])}",
      parent_session: "main-life-#{System.unique_integer([:positive])}",
      owner_id: "default",
      operation: "phone_call.start",
      authorization: "direct",
      snapshot: %{
        origin_kind: "chat",
        delivery_mode: "origin",
        platform: "telegram",
        destination: "40017",
        thread: nil,
        send_opts: nil,
        origin_conversation: ["telegram", "40017", "root"]
      }
    }
  end

  defp start_call!(names) do
    request = request()
    TelemetryCapture.attach(@closers, parent_session: request.parent_session)
    assert {:ok, %{call_id: id, reused: false}} = Manager.start_call(request, names.manager)
    assert_receive {:create, task, _create_request}
    # The worker registers in its own subtree's registry.
    [{worker, _value}] = Registry.lookup(names.call_registry, id)
    %{id: id, worker: worker, create: task}
  end

  defp live!(call) do
    Fakes.answer(
      call.create,
      {:ok, %{session_id: @session, http_status: 201, transport_type: "sip"}}
    )

    assert_receive {:attach, sideband, @session, _api_key}
    send(call.worker, {:phone_call_transport, sideband, :attached})

    send(
      call.worker,
      {:phone_call_transport, sideband,
       {:event, {:answered, %{session_id: @session, event_id: nil}}}}
    )

    # Nobody speaks within the opening's wait: the opening goes once.
    assert_receive {:scheduled, {:phone_call_timer, :opening, _token} = opening, _ms}
    send(call.worker, opening)
    assert_receive {:said, nil, _opening}
    Map.put(call, :sideband, sideband)
  end

  # Moves the monotonic clock past any speech the worker has taken in, so an
  # end does not wait for it. The worker stamps a line as said only once it has
  # left, after this test has heard it leave: `Fakes.advance_clock!/3` puts
  # that stamp behind the move.
  defp quiet!(ctx, call), do: Fakes.advance_clock!(ctx.clock, call.worker, 60_000)

  # What the Manager did not do is read only once it has answered a call of
  # its own: it emits a call's closer before it asks for that call's cleanup,
  # and a hang-up it asked for stays in its state until the answer is in.
  # `manager` is the pid from before the worker was lost, so a Manager that
  # died and came back is not read as one that asked for nothing.
  defp no_cleanup_asked!(manager) when is_pid(manager) do
    assert %{cleanups: cleanups} = :sys.get_state(manager)
    assert cleanups == %{}
    refute_received {:manager_hangup, _session}
  end

  defp closer! do
    assert_receive {:telemetry, [:fermix, :phone_call, _closer], _measurements, meta}
    meta
  end

  # Kills the worker once the Manager's monitor is in place, as a crash would.
  defp kill!(call, names) do
    manager = GenServer.whereis(names.manager)
    assert {:monitored_by, monitors} = Process.info(call.worker, :monitored_by)
    assert manager in monitors
    Process.exit(call.worker, :kill)
  end

  # Another process does the kill, so the trigger waits until the target has
  # taken this monitor in.
  defp monitored!(pid) do
    ref = Process.monitor(pid)
    assert {:monitored_by, monitors} = Process.info(pid, :monitored_by)
    assert self() in monitors
    ref
  end

  defp row!(repo, id) do
    {:ok, row} = Ledger.get(id, server: repo)
    row
  end

  describe "under the Manager" do
    test "a whole call: one create, the Manager writes its outcome and usage once", ctx do
      confirmed = %Outcome{
        outcome: :confirmed,
        facts: %{date: "2031-03-08", local_time: "19:30", timezone: "America/New_York"},
        excerpts: [%{speaker: :remote, text: "Booked for two.", start_ms: 1, end_ms: 2}]
      }

      Fakes.script(:extract, {:result, {:ok, confirmed}})
      repo = repo!(ctx, true)
      names = subtree!(ctx, repo)
      call = names |> start_call!() |> live!()

      closed = %{reason: "remote_hangup", seconds: 95.0, event_id: nil}

      send(
        call.worker,
        {:phone_call_transport, call.sideband, {:event, {:session_closed, closed}}}
      )

      meta = closer!()
      assert meta.status == "ended"
      row = row!(repo, call.id)
      assert row.outcome == "confirmed"
      assert row.voice_seconds == 95
      assert row.usage_state == "voice_duration_confirmed"
      assert row.provider_session_id == @session
      refute_received {:create, _task, _request}
      refute_received {:manager_hangup, _session}
    end

    test "killed while its create is in flight: dispatch_unknown, nothing sent again", ctx do
      repo = repo!(ctx, true)
      names = subtree!(ctx, repo)
      call = start_call!(names)
      task_ref = monitored!(call.create)

      capture_log(fn -> kill!(call, names) end)

      assert_receive {:DOWN, ^task_ref, :process, _task, :killed}
      assert closer!().status == "dispatch_unknown"
      assert DynamicSupervisor.which_children(names.call_supervisor) == []
      assert {:error, {:slot_held, holder}} = Manager.start_call(request(), names.manager)
      assert holder == call.id
      refute_received {:create, _task, _request}
      refute_received {:manager_hangup, _session}
    end

    test "killed while live: closure_unconfirmed and the Manager's one cleanup", ctx do
      repo = repo!(ctx, true)
      names = subtree!(ctx, repo)
      call = names |> start_call!() |> live!()

      capture_log(fn -> kill!(call, names) end)

      assert closer!().status == "closure_unconfirmed"
      assert_receive {:manager_hangup, @session}
      row = row!(repo, call.id)
      assert row.cleanup_attempts == 1
      assert row.outcome == "unknown"
      refute_received {:hangup, _task, _session}
      refute_received {:create, _task, _request}
    end

    # `session.closed` is on the row before the outcome is read, so a worker
    # lost after it leaves an end the Manager settles as ended, hanging up
    # nothing.
    test "killed while reading its outcome after session.closed: settled ended", ctx do
      Fakes.script(:extract, :wait)
      repo = repo!(ctx, true)
      names = subtree!(ctx, repo)
      manager = GenServer.whereis(names.manager)
      call = names |> start_call!() |> live!()

      closed = %{reason: "remote_hangup", seconds: 30, event_id: nil}

      send(
        call.worker,
        {:phone_call_transport, call.sideband, {:event, {:session_closed, closed}}}
      )

      assert_receive {:extract, _entries, _facts, _opts}
      row = row!(repo, call.id)
      assert %DateTime{} = row.closed_at
      assert row.closure_reason == "remote_hangup"
      assert row.voice_seconds == 30

      capture_log(fn -> kill!(call, names) end)

      assert closer!().status == "ended"
      no_cleanup_asked!(manager)
      refute_received {:create, _task, _request}
    end

    test "the worker's hang-up and the Manager's after it are counted on one row", ctx do
      repo = repo!(ctx, true)
      names = subtree!(ctx, repo)
      call = names |> start_call!() |> live!()
      quiet!(ctx, call)

      :ok = Call.cancel(call.worker, :owner)
      assert_receive {:hangup, _task, @session}
      assert_receive {:scheduled, {:phone_call_timer, :drain, _token}, _ms}

      # The worker hung up, then is lost before it reports: nothing proves the
      # call over, so the Manager hangs up too, counted after the worker's.
      capture_log(fn -> kill!(call, names) end)

      assert closer!().status == "closure_unconfirmed"
      assert_receive {:manager_hangup, @session}
      assert row!(repo, call.id).cleanup_attempts == 2
      refute_received {:hangup, _task, _session}
    end

    test "the off switch with a create in flight closes the session it returns, once", ctx do
      repo = repo!(ctx, true)
      names = subtree!(ctx, repo)
      call = start_call!(names)

      assert %{cancelled: 0, stopping: 1} = Manager.disable(names.manager)

      Fakes.answer(
        call.create,
        {:ok, %{session_id: @session, http_status: 201, transport_type: "sip"}}
      )

      assert_receive {:hangup, _task, @session}
      meta = closer!()
      assert meta.status == "closure_unconfirmed"
      assert row!(repo, call.id).failure_reason == "phone_calls_disabled"

      assert :ok = Manager.enable(names.manager)
      assert {:error, {:slot_held, _holder}} = Manager.start_call(request(), names.manager)
      refute_received {:create, _task, _request}
      refute_received {:attach, _sideband, _session, _key}
    end

    test "a Manager restart mid-call ends the worker and dials nothing again", ctx do
      repo = repo!(ctx, true)
      names = subtree!(ctx, repo, reconcile: true)
      call = names |> start_call!() |> live!()
      worker_ref = monitored!(call.worker)

      capture_log(fn ->
        Process.exit(GenServer.whereis(names.manager), :kill)
        assert_receive {:DOWN, ^worker_ref, :process, _worker, _reason}
        assert closer!().status == "closure_unconfirmed"
      end)

      assert_receive {:manager_hangup, @session}
      assert row!(repo, call.id).failure_reason == "engine_restarted"
      assert DynamicSupervisor.which_children(names.call_supervisor) == []
      refute_received {:create, _task, _request}
    end
  end

  # M108 §09: the section's engine chooses the profile admission stamps on the
  # row, through the real Manager and worker over the fake transport, and a
  # section that is not set up for its engine is refused in Readiness's words.
  describe "the engine the section names" do
    # What the test host cannot settle: this engine the primary, durable
    # memory, the backend, the trunk password and the routes. The section's
    # API key is read from the providers each test sets.
    @host [
      primary?: true,
      durable_memory?: true,
      call_backend?: true,
      sip_password?: true,
      route?: true
    ]
    @no_helper "/nonexistent/fermix-invented/fermix-sip"

    setup do
      providers = Application.fetch_env(:fermix_core, :providers)

      on_exit(fn ->
        case providers do
          {:ok, value} -> Application.put_env(:fermix_core, :providers, value)
          :error -> Application.delete_env(:fermix_core, :providers)
        end
      end)

      :ok
    end

    defp section_subtree!(ctx, repo, section, host) do
      readiness = fn -> Readiness.current([config: section.()] ++ host) end
      subtree!(ctx, repo, call_module: EngineShim, config: section, readiness: readiness)
    end

    for {engine, voice, profile_id, provider} <- [
          {"openai_live", "marin", "telnyx_credential_v1", :openai},
          {"xai_realtime", "eve", "telnyx_credential_grok_v1", :xai}
        ] do
      @engine {engine, voice, profile_id, provider}
      test "a #{engine} section admits a row of its own profile and dials it once", ctx do
        {engine, voice, profile_id, provider} = @engine
        profile = CarrierProfile.fetch!(profile_id)
        Application.put_env(:fermix_core, :providers, [{provider, [api_key: "sk-invented-e2e"]}])
        section = fn -> %{Fakes.config() | engine: engine, voice: voice} end
        repo = repo!(ctx, true)
        names = section_subtree!(ctx, repo, section, @host ++ [phone_helper?: true])

        request = request()
        TelemetryCapture.attach(@closers, parent_session: request.parent_session)
        assert {:ok, %{call_id: id, reused: false}} = Manager.start_call(request, names.manager)
        assert_receive {:create, task, create}

        row = row!(repo, id)
        assert {row.carrier_profile, row.model, row.voice} == {profile_id, profile.model, voice}
        assert row.prompt_version == Prompt.version(profile)
        assert {create.model, create.voice} == {profile.model, voice}

        Fakes.answer(task, {:error, {:not_sent, :econnrefused}})
        assert closer!().status == "failed"
        refute_received {:create, _task, _request}
      end
    end

    test "a Grok section not set up refuses in Readiness's words and dials nothing", ctx do
      # An OpenAI key, which never places a Grok call, and no phone helper.
      Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-invented-e2e"])
      section = fn -> %{Fakes.config() | engine: "xai_realtime", voice: "eve"} end
      host = @host ++ [transport_opts: [sip_helper_path: @no_helper]]
      repo = repo!(ctx, true)
      names = section_subtree!(ctx, repo, section, host)
      reasons = [:xai_api_key_missing, :phone_helper_missing]

      assert Manager.start_call(request(), names.manager) == {:error, {:needs_setup, reasons}}

      assert {:ok, %{"state" => "needs_setup", "sentence" => sentence}} =
               PhoneCallFacts.summary(config: section.(), repo: repo, now: @t0, readiness: host)

      assert sentence == Enum.map_join(reasons, " ", &Readiness.sentence/1)
      assert sentence =~ "SpaceXAI API key"
      assert sentence =~ "phone helper"
      refute_received {:create, _task, _request}
    end
  end

  describe "booting the subtree" do
    # The first boot of a fresh home ("Gates and the world they inspect"):
    # every reader judges the wiring the composition root handed the subtree,
    # the Manager's admission and the settings status alike, so an install
    # whose wiring names a helper that is there reads no helper missing, and
    # one whose wiring names a helper that is not there reads it missing. The
    # test build's own wiring names none, which is the release's default
    # path: a build carries no helper there until one is installed, as a
    # checkout that places real calls has, so there the readers are held to
    # the file.
    @tag :tmp_dir
    test "a fresh home's first boot judges the subtree's own wiring, every reader alike", ctx do
      helper = Path.join(ctx.tmp_dir, "fermix-sip")
      File.write!(helper, "#!/bin/sh\n")
      absent = Path.join(ctx.tmp_dir, "no-fermix-sip")
      installed? = File.regular?(PhoneLeg.default_binary_path())

      Application.put_env(:fermix_core, :phone_calls,
        enabled: true,
        engine: "xai_realtime",
        caller_number: Fakes.caller(),
        sip_username: "fermixtrunk01"
      )

      for {wiring, missing?} <- [
            {[sip_helper_path: helper], false},
            {[sip_helper_path: absent], true},
            {CoreApplication.phone_calls_opts()[:call_args].transport_opts, not installed?}
          ] do
        unique = System.unique_integer([:positive])
        boot = %{ctx | unique: unique, db_path: ctx.db_path <> "-#{unique}"}
        repo = repo!(boot, true)

        opts =
          CoreApplication.phone_calls_opts()
          |> Keyword.merge(
            names: names(boot),
            repo: repo,
            reconcile: true,
            call_args: %{transport_opts: wiring, delegate: nil}
          )

        start_supervised!({FermixCore.PhoneCalls.Supervisor, opts}, id: {:boot, unique})
        manager = names(boot).manager
        assert Manager.transport_opts(manager) == wiring

        assert {:error, {:needs_setup, admitted}} = Manager.start_call(request(), manager)

        assert {:ok, %{"readiness" => %{"missing" => listed}}} =
                 PhoneCallFacts.status(manager: manager, repo: repo, now: @t0)

        status = Enum.map(listed, &String.to_existing_atom(&1["requirement"]))
        assert :phone_helper_missing in admitted == missing?, inspect(wiring)
        assert :phone_helper_missing in status == missing?, inspect(wiring)
        assert {:ok, []} = Ledger.list_recent("default", server: repo)
        # One subtree at a time: its Grok bridges' tree runs under fixed names.
        :ok = stop_supervised({:boot, unique})
      end
    end

    test "the production options name the worker and a one-attempt hangup", _ctx do
      opts = CoreApplication.phone_calls_opts()
      assert Keyword.fetch!(opts, :call_module) == Call
      assert is_function(Keyword.fetch!(opts, :hangup), 1)

      # The test build's transport refuses every call, and it configures no
      # backend.
      assert Keyword.fetch!(opts, :call_args) == %{
               transport_opts: [refused: :test_build],
               delegate: nil
             }

      # Handed a row, it hangs up through the row's own profile's transport.
      row = %{carrier_profile: "telnyx_credential_v1", provider_session_id: @session}
      assert {:error, {:not_sent, :test_build}} = Keyword.fetch!(opts, :hangup).(row)
    end

    test "a fresh home with phone calls off and no rows: it boots and refuses a start", ctx do
      repo = repo!(ctx, true)

      opts =
        CoreApplication.phone_calls_opts()
        |> Keyword.merge(names: names(ctx), repo: repo, reconcile: true)

      start_supervised!({FermixCore.PhoneCalls.Supervisor, opts})

      assert {:error, :disabled} = Manager.start_call(request(), names(ctx).manager)
      assert {:ok, []} = Ledger.list_recent("default", server: repo)
      assert is_pid(GenServer.whereis(names(ctx).manager))
    end

    test "durable memory off: it boots, nothing crashes, and nothing can dial", ctx do
      repo = repo!(ctx, false)

      log =
        capture_log(fn ->
          names = subtree!(ctx, repo, reconcile: true)
          assert {:error, :disabled} = Manager.start_call(request(), names.manager)
          assert DynamicSupervisor.which_children(names.call_supervisor) == []
          assert is_pid(GenServer.whereis(names.manager))
        end)

      # A home with memory off has no ledger: the boot scans nothing and says so
      # once, at info (`manager_test.exs` reads that line), never as a failure.
      refute log =~ "scan failed"
      refute log =~ "prune failed"
      refute_received {:create, _task, _request}
    end
  end
end
