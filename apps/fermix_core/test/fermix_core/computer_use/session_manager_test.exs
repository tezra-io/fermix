defmodule FermixCore.ComputerUse.SessionManagerTest do
  use ExUnit.Case, async: false

  alias FermixCore.ComputerUse.Config
  alias FermixCore.ComputerUse.OperatorStop
  alias FermixCore.ComputerUse.Session
  alias FermixCore.ComputerUse.SessionManager
  alias FermixCore.ComputerUse.Supervisor, as: CuSupervisor
  alias FermixCore.Realtime.HandedOverCalls

  defmodule StubDriver do
    @behaviour Compux.Driver

    @impl true
    def start(opts), do: {:ok, %{test_pid: Keyword.fetch!(opts, :test_pid)}}

    # A real helper's handshake lists what it offers (M86 F1).
    @impl true
    def execute(_state, %{"action" => "hello"}),
      do: {:ok, %{"actions" => Compux.Protocol.actions(), "capabilities" => %{}}}

    def execute(_state, _request), do: {:ok, %{"ok" => true}}

    @impl true
    def stop(_state), do: :ok
  end

  # Blocks inside the ACTION, and answers a control at once from a separate call —
  # which is the shape the real wire has: the helper's control reader is not its
  # action worker. The ack names the request still under way, which is the fact
  # `/pause` has to tell the human, so the double tracks it in an Agent.
  defmodule BlockingDriver do
    @behaviour Compux.Driver

    @impl true
    def start(opts) do
      {:ok, in_flight} = Agent.start_link(fn -> nil end)
      {:ok, %{test_pid: Keyword.fetch!(opts, :test_pid), in_flight: in_flight}}
    end

    @impl true
    def execute(_state, %{"action" => "probe"}), do: {:ok, %{"input_control" => true}}

    # The handshake reading every session takes at start (M86 F1) is not an
    # action, so it answers at once, as a real helper's cached identity does.
    def execute(_state, %{"action" => "hello"}),
      do: {:ok, %{"actions" => Compux.Protocol.actions(), "capabilities" => %{}}}

    def execute(%{test_pid: pid, in_flight: in_flight}, request) do
      send(pid, {:driver_entered, request, self()})
      Agent.update(in_flight, fn _ -> "r-" <> request["action"] end)

      receive do
        :driver_release ->
          Agent.update(in_flight, fn _ -> nil end)
          {:ok, %{"ok" => true}}
      after
        5_000 -> {:error, :test_driver_never_released}
      end
    end

    @impl true
    def control(%{in_flight: in_flight}, action) do
      {:ok,
       %{
         action: action,
         ok: true,
         authorization_generation: 2,
         in_flight_request_id: Agent.get(in_flight, & &1)
       }}
    end

    @impl true
    def stop(_state), do: :ok
  end

  setup do
    start_supervised!(CuSupervisor)
    %{config: Config.normalize(enabled: true)}
  end

  defp stub_driver, do: {StubDriver, [test_pid: self()]}

  defp context(extra \\ %{}) do
    Map.merge(%{agent_name: "main", conversation_key: {"cli", "c1", :root}}, extra)
  end

  test "ensure starts a session and reuses it for the same conversation", %{config: config} do
    ctx = context(%{computer_use_origin: :interactive})

    assert {:ok, pid} = SessionManager.ensure(config, ctx, driver: stub_driver())
    assert is_pid(pid)
    assert {:ok, ^pid} = SessionManager.ensure(config, ctx, driver: stub_driver())
    assert {:ok, ^pid} = SessionManager.lookup(ctx)
  end

  test "different conversations get different sessions", %{config: config} do
    {:ok, p1} =
      SessionManager.ensure(
        config,
        context(%{conversation_key: {"cli", "a", :root}, computer_use_origin: :interactive}),
        driver: stub_driver()
      )

    {:ok, p2} =
      SessionManager.ensure(
        config,
        context(%{conversation_key: {"cli", "b", :root}, computer_use_origin: :interactive}),
        driver: stub_driver()
      )

    refute p1 == p2
  end

  test "host mode fails closed for an unattended origin and starts no session" do
    config = Config.normalize(enabled: true)
    ctx = context(%{computer_use_origin: :scheduled})

    assert {:error, {:host_start_refused, :scheduled}} =
             SessionManager.ensure(config, ctx, driver: stub_driver())

    assert :error = SessionManager.lookup(ctx)
  end

  test "host mode fails closed when no origin is set (unattended is the safe default)" do
    config = Config.normalize(enabled: true)
    # A context that never declared an origin (e.g. a scheduled job) must NOT inherit
    # an attended origin — it defaults to :unattended and is refused.
    ctx = context()

    assert {:error, {:host_start_refused, :unattended}} =
             SessionManager.ensure(config, ctx, driver: stub_driver())

    assert :error = SessionManager.lookup(ctx)
  end

  # A session outlives the turn that opened it, so a later unattended turn in the
  # same conversation (a coding-run notice re-entering an ACP session that has
  # ended) must meet the same gate rather than inherit the live session.
  test "an unattended origin cannot drive a session an attended turn left open", %{
    config: config
  } do
    {:ok, pid} =
      SessionManager.ensure(config, context(%{computer_use_origin: :interactive}),
        driver: stub_driver()
      )

    assert {:error, {:host_start_refused, :unattended}} =
             SessionManager.ensure(config, context(%{computer_use_origin: :unattended}),
               driver: stub_driver()
             )

    assert {:ok, ^pid} = SessionManager.lookup(context())
  end

  # A Buzz-wired ACP session is a channel other people can post in, so its turn is
  # not proof the owner is present (owner decision, MOB-1). The refusal comes
  # before the Stop hold, which a different turn's check would otherwise lift, and
  # before the registry lookup, so it can neither start a session nor drive one an
  # attended turn left open.
  describe "a shared Buzz channel" do
    @buzz_env %{"BUZZ_RELAY_URL" => "wss://relay.example.test", "PATH" => "/usr/bin"}

    test "is refused before the stop hold and before an existing session is handed back", %{
      config: config
    } do
      {:ok, pid} =
        SessionManager.ensure(config, context(%{computer_use_origin: :interactive}),
          driver: stub_driver()
        )

      OperatorStop.record(context().conversation_key, "turn-stopped")

      buzz =
        context(%{
          computer_use_origin: :interactive,
          session_env: @buzz_env,
          session_id: "turn-from-buzz"
        })

      assert {:error, :shared_channel} =
               SessionManager.ensure(config, buzz, driver: stub_driver())

      # The stopped turn's hold is intact: the Buzz turn never reached the check
      # that clears it for any other turn.
      assert {:error, :operator_stopped} =
               OperatorStop.check(context().conversation_key, "turn-stopped")

      assert {:ok, ^pid} = SessionManager.lookup(context())
    end

    test "starts no session when none is running", %{config: config} do
      buzz = context(%{computer_use_origin: :interactive, session_env: @buzz_env})

      assert {:error, :shared_channel} =
               SessionManager.ensure(config, buzz, driver: stub_driver())

      assert :error = SessionManager.lookup(buzz)
    end

    test "an editor session without a relay starts as before", %{config: config} do
      zed = context(%{computer_use_origin: :interactive, session_env: %{"PATH" => "/usr/bin"}})

      assert {:ok, pid} = SessionManager.ensure(config, zed, driver: stub_driver())
      assert is_pid(pid)
    end

    test "an unattended origin keeps its own reason", %{config: config} do
      buzz = context(%{computer_use_origin: :unattended, session_env: @buzz_env})

      assert {:error, {:host_start_refused, :unattended}} =
               SessionManager.ensure(config, buzz, driver: stub_driver())
    end
  end

  # M119 decision 8: a call that ended and handed its tasks to the chat takes
  # the screen from every turn of it, read through the one test both doors to
  # the screen ask (`Temporal.Access.owner_at_screen/1`), and from nothing else.
  describe "a voice task its call handed over" do
    @ended "live_call_41"

    setup do
      calls = :"session_manager_handed_over_#{System.unique_integer([:positive])}"
      start_supervised!({HandedOverCalls, name: calls})
      %{calls: calls}
    end

    defp call_turn(call, ctx, extra \\ %{}) do
      %{computer_use_origin: :voice, voice_call_id: call, handed_over_calls: ctx.calls}
      |> Map.merge(%{session_id: "voice_delegation_#{System.unique_integer([:positive])}"})
      |> Map.merge(extra)
      |> context()
    end

    test "is refused before a session is started, and starts no driver", ctx do
      :ok = HandedOverCalls.hold(@ended, ctx.calls)

      assert {:error, :handed_over} =
               SessionManager.ensure(ctx.config, call_turn(@ended, ctx), driver: stub_driver())

      assert :error = SessionManager.lookup(context())
    end

    test "is refused the session the conversation already holds", ctx do
      task = call_turn(@ended, ctx)
      {:ok, _pid} = SessionManager.ensure(ctx.config, task, driver: stub_driver())
      :ok = HandedOverCalls.hold(@ended, ctx.calls)

      assert {:error, :handed_over} =
               SessionManager.ensure(ctx.config, task, driver: stub_driver())
    end

    # A skill's worker runs under a session id of its own, but on its parent's
    # call (`Capabilities.Skill.invoke`), so it loses the screen with it.
    test "is refused to a skill's worker of that call", ctx do
      :ok = HandedOverCalls.hold(@ended, ctx.calls)
      worker = call_turn(@ended, ctx, %{skill_depth: 1, session_id: "skill-worker-1"})

      assert {:error, :handed_over} =
               SessionManager.ensure(ctx.config, worker, driver: stub_driver())
    end

    test "leaves a typed turn of the same conversation its session", ctx do
      {:ok, pid} =
        SessionManager.ensure(ctx.config, call_turn(@ended, ctx), driver: stub_driver())

      :ok = HandedOverCalls.hold(@ended, ctx.calls)

      typed =
        context(%{
          computer_use_origin: :interactive,
          session_id: "main-42",
          handed_over_calls: ctx.calls
        })

      assert {:ok, ^pid} = SessionManager.ensure(ctx.config, typed, driver: stub_driver())
    end

    test "leaves a task still on its call the screen", ctx do
      :ok = HandedOverCalls.hold(@ended, ctx.calls)

      assert {:ok, pid} =
               SessionManager.ensure(ctx.config, call_turn("live_call_43", ctx),
                 driver: stub_driver()
               )

      assert is_pid(pid)
    end

    # The precheck reads the one test in place of the origin gate alone: every
    # turn that reached a screen before still does, and every one refused
    # still is, by the same reason.
    test "changes nothing for a turn whose call was not handed over", ctx do
      :ok = HandedOverCalls.hold(@ended, ctx.calls)

      for extra <- [
            %{skill_depth: 1, session_id: "skill-worker-2"},
            %{
              computer_use_origin: :interactive,
              harness_continuation_depth: 1,
              voice_call_id: nil
            },
            %{computer_use_origin: :interactive, skill_depth: 1, voice_call_id: nil}
          ] do
        turn = call_turn("live_call_44", ctx, extra)
        assert {:ok, pid} = SessionManager.ensure(ctx.config, turn, driver: stub_driver())
        assert is_pid(pid)
      end

      for origin <- [:unattended, nil] do
        turn = call_turn("live_call_44", ctx, %{computer_use_origin: origin})

        assert {:error, {:host_start_refused, ^origin}} =
                 SessionManager.ensure(ctx.config, turn, driver: stub_driver())
      end
    end
  end

  test "host mode starts a session from an attended origin" do
    config = Config.normalize(enabled: true)
    ctx = context(%{computer_use_origin: :voice})

    assert {:ok, pid} = SessionManager.ensure(config, ctx, driver: stub_driver())
    assert is_pid(pid)
  end

  test "lookup returns :error when no session exists for the conversation" do
    assert :error = SessionManager.lookup(context())
  end

  test "abort tears down a running session and it does NOT restart", %{config: config} do
    ctx = context(%{computer_use_origin: :voice})
    {:ok, pid} = SessionManager.ensure(config, ctx, driver: stub_driver())
    ref = Process.monitor(pid)

    assert :ok = SessionManager.abort(ctx)

    # The contract boundary is `abort/1` RETURNING, not the `:DOWN` landing, so
    # this asserts before awaiting the monitor deliberately. `Registry` sweeps a
    # dead pid from its OWN monitor, a separate message with no ordering
    # guarantee against the caller's; waiting on `:DOWN` first would assert an
    # ordering no caller can rely on. It matters beyond tidiness because
    # `ensure/3` hands back whatever the registry holds, so a surviving entry
    # resumes a dead pid instead of starting a fresh session.
    assert :error = SessionManager.lookup(ctx)
    assert [] = DynamicSupervisor.which_children(CuSupervisor.session_supervisor())

    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

    # A :permanent child would be RESTARTED by the supervisor here, re-registering
    # under the same key — the teardown-defeating blocker. Asserted on the child
    # spec rather than by sleeping and re-reading the registry: the restart
    # strategy is the thing that must not regress, and it is knowable without
    # waiting for a restart that should never come.
    assert %{restart: :temporary} = Session.child_spec([])
    assert :error = SessionManager.lookup(ctx)
  end

  test "abort is a no-op when no session exists for the conversation" do
    assert :ok = SessionManager.abort(context(%{conversation_key: {"cli", "nope", :root}}))
  end

  test "abort is a no-op when the context carries no conversation key" do
    assert :ok = SessionManager.abort(%{agent_name: "realtime"})
  end

  test "abort is a clean no-op when the registry is not running (CU disabled)" do
    # Its whole supervisor is gated on ComputerUse.ready?/0, so when CU is
    # disabled the registry does not exist — the voice teardown backstop that
    # calls abort on EVERY call end must not crash there.
    :ok = stop_supervised(CuSupervisor)
    refute is_pid(Process.whereis(CuSupervisor.registry()))

    assert :ok = SessionManager.abort(context(%{computer_use_origin: :voice}))
  end

  test "pause/resume flip a running session's guard without tearing it down", %{config: config} do
    ctx = context(%{computer_use_origin: :interactive})
    {:ok, pid} = SessionManager.ensure(config, ctx, driver: stub_driver())

    assert :paused = SessionManager.pause(ctx)
    # unlike abort, the session stays alive and registered
    assert Process.alive?(pid)
    assert {:ok, ^pid} = SessionManager.lookup(ctx)
    assert Session.paused?(pid)

    assert :resumed = SessionManager.resume(ctx)
    refute Session.paused?(pid)
    assert {:ok, ^pid} = SessionManager.lookup(ctx)
  end

  # A session too wedged to answer a control at all. Every surface renders
  # `:unconfirmed` as "the helper was shut down", so that has to be TRUE on this
  # branch too — reporting it while leaving the session alive and paused is exactly
  # the lie the verdict exists to avoid.
  defmodule DeafSession do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

    @impl true
    def init(_opts), do: {:ok, %{}}

    @impl true
    def handle_call(_message, _from, state) do
      # Longer than any control budget, and bounded so the suite cannot hang.
      Process.sleep(60_000)
      {:reply, :paused, state}
    end
  end

  test "a session that never answers a control is ended, so :unconfirmed stays true" do
    ctx = context(%{computer_use_origin: :interactive})
    key = ctx.conversation_key

    {:ok, pid} =
      DynamicSupervisor.start_child(CuSupervisor.session_supervisor(), %{
        id: DeafSession,
        start:
          {DeafSession, :start_link, [[name: {:via, Registry, {CuSupervisor.registry(), key}}]]},
        restart: :temporary,
        shutdown: 1_000
      })

    ref = Process.monitor(pid)

    assert :unconfirmed = SessionManager.pause(ctx)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
  end

  # `/pause` must tell the human the truth about an action already inside the
  # helper. The fact now comes from the helper's own acknowledgement, which names
  # the request it is still running — no Registry flag, no window between reading
  # one and the action starting. The driver lives in the session's `ActionWorker`,
  # so `self()` inside the double is that worker.
  test "pause reports an action already in flight, from the helper's own ack", %{config: config} do
    ctx = context(%{computer_use_origin: :interactive})
    {:ok, pid} = SessionManager.ensure(config, ctx, driver: {BlockingDriver, [test_pid: self()]})

    assert :paused = SessionManager.pause(ctx)
    assert :resumed = SessionManager.resume(ctx)

    action =
      Task.async(fn ->
        {:ok, :auto, request} = Session.classify(pid, %{"action" => "screenshot"})
        Session.execute(pid, request)
      end)

    assert_receive {:driver_entered, %{"action" => "screenshot"}, worker}, 1_000
    assert worker != pid

    assert :paused_in_flight = SessionManager.pause(ctx)

    send(worker, :driver_release)
    assert {:ok, _result} = Task.await(action)

    # The flag is set before the control goes out, so the guard is armed the moment
    # the in-flight action finishes — not only once its reply has been delivered.
    assert Session.paused?(pid)

    # Nothing is under way any more, so the next `/pause` is the idle sentence.
    :resumed = SessionManager.resume(ctx)
    assert :paused = SessionManager.pause(ctx)
  end

  test "session_id answers nil for anything that is not a live registered session" do
    # A tool context may carry any `GenServer.server()`; raising here would lose the
    # exec event for an action that already ran.
    assert SessionManager.session_id(:not_a_session) == nil
    assert SessionManager.session_id(make_ref()) == nil
    assert SessionManager.session_id({:via, Registry, {CuSupervisor.registry(), :nope}}) == nil
  end

  test "a running session publishes its lifecycle id where a tool exec can read it", %{
    config: config
  } do
    ctx = context(%{computer_use_origin: :interactive})
    {:ok, pid} = SessionManager.ensure(config, ctx, driver: stub_driver())

    assert "cua_" <> _ = SessionManager.session_id(pid)
  end

  test "session_id is nil for a session started outside the registry" do
    session =
      start_supervised!(
        {Session,
         [
           config: Config.normalize(enabled: true),
           driver: stub_driver(),
           origin: :interactive,
           session_id: "cua_unregistered"
         ]}
      )

    assert SessionManager.session_id(session) == nil
  end

  test "pause/resume are :no_session no-ops when nothing is running" do
    assert :no_session = SessionManager.pause(context(%{conversation_key: {"cli", "x", :root}}))
    assert :no_session = SessionManager.resume(context(%{conversation_key: {"cli", "x", :root}}))
    assert :no_session = SessionManager.pause(%{agent_name: "realtime"})
  end

  test "pause is a clean :no_session when the registry is not running (CU disabled)" do
    :ok = stop_supervised(CuSupervisor)
    refute is_pid(Process.whereis(CuSupervisor.registry()))
    assert :no_session = SessionManager.pause(context(%{computer_use_origin: :voice}))
  end
end
