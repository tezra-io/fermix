defmodule FermixCore.ComputerUse.ScopeSessionTest do
  @moduledoc """
  A window-control scope's own computer-use session (M119 section 06, "One
  fence for the lifetime of the request"; section 04C rows "The chat's own
  computer-use session" and "The 80-action budget"): opened only through
  `SessionManager` and its prechecks, keyed by the scope, bound to one window
  by id, ended with its owner, and fenced on the turn its owner names.

  Every reply is the window-control double's (`FermixTestSupport.
  WindowControlDouble`); nothing reaches a real helper. async: false, because
  the computer-use tree (its registry, `OperatorStop`, `InputOwner`) is one
  per VM.
  """

  use ExUnit.Case, async: false

  alias FermixCore.ComputerUse.Config
  alias FermixCore.ComputerUse.OperatorStop
  alias FermixCore.ComputerUse.Primitive
  alias FermixCore.ComputerUse.Scope
  alias FermixCore.ComputerUse.Session
  alias FermixCore.ComputerUse.SessionManager
  alias FermixCore.ComputerUse.Supervisor, as: CuSupervisor
  alias FermixCore.Realtime.HandedOverCalls
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.WatchedProcess
  alias FermixTestSupport.WindowControlDouble, as: Double

  @scope "scope-7f3a"
  @turn "voice_delegation_101"
  # The run that opened the scope (a call's own id), which its lifecycle rows
  # name as their parent session.
  @opener "voice_live:63"

  # How long a test waits for a task or a process it is owed an answer by.
  @await_ms 10_000

  # The world and the owner first, so the sessions end before them and a
  # session's teardown still reaches its helper.
  setup do
    world = start_supervised!(Double.child_spec(self()))
    owner = start_supervised!(%{id: :owner, start: {Agent, :start_link, [fn -> nil end]}})
    start_supervised!(CuSupervisor)
    %{config: Config.normalize(enabled: true), world: world, owner: owner}
  end

  defp turn(extra \\ %{}) do
    Map.merge(%{computer_use_origin: :voice, session_id: @turn, agent_name: "main"}, extra)
  end

  defp open(ctx, context \\ turn(), opts \\ []) do
    SessionManager.ensure_scope(
      Keyword.get(opts, :config, ctx.config),
      context,
      Keyword.merge(
        [
          scope: @scope,
          owner: ctx.owner,
          window_id: Double.window_id(),
          parent_session: @opener,
          driver: Double.driver(ctx.world)
        ],
        opts
      )
    )
  end

  defp listing(session, context \\ turn()) do
    assert {:executed, _request, {:ok, %{reply: reply}}} =
             Primitive.run(session, %{"action" => "elements", "scope" => "window"}, context)

    reply
  end

  defp ref(reply, label) do
    Enum.find_value(reply["elements"], &(&1["label"] == label and &1["element_ref"])) ||
      flunk("the listing has no #{label}")
  end

  defp toggle(session, reply, label, on, context \\ turn()) do
    params = %{
      "action" => "toggle",
      "observation_id" => reply["observation_id"],
      "element_ref" => ref(reply, label),
      "on" => on
    }

    Primitive.run(session, params, context)
  end

  describe "opening" do
    test "binds the chosen window by id from a fresh listing, keyed by the scope", ctx do
      assert {:ok, %{session: session, scope: @scope, generation: 1}} = open(ctx)

      # Bound semantic (compux protocol 13, M119 section 11 change 6): listed
      # from the window server alone and bound by its controls alone, so
      # neither names a display.
      assert_receive {:double_request, "windows", windows}
      assert windows["fermix_turn"].session_id == @turn
      assert windows["mode"] == "semantic"
      refute Map.has_key?(windows, "display")
      assert_receive {:double_request, "select_target", %{"window_id" => 4242} = select}
      assert select["mode"] == "semantic"
      refute Map.has_key?(select, "display")

      assert {:ok, ^session} = SessionManager.scope_session(@scope)
      assert {:ok, status} = Session.scope_status(session)
      assert status.turn == @turn
      # The bind's two requests are the opening turn's.
      assert status.requests == 2
      assert status.target.generation == 1
      assert status.target.selected["app"] == "WindowControlFixture"
      # The identity the window's process proved is kept as the helper said it,
      # `null` included: the reviewed-surface lookup reads it.
      assert Map.fetch(status.target.selected, "identity") == {:ok, nil}

      # The conversation's own session is another key, and none was opened.
      assert :error = SessionManager.lookup(%{conversation_key: {"cli", "c1", :root}})
    end

    # The opener names the run the session belongs to; a turn is one request
    # within it, renamed with each.
    test "names the opener's run as its parent session, and needs one", ctx do
      TelemetryCapture.attach([[:fermix, :computer_use, :session_start]], parent_session: @opener)
      assert {:ok, _scope} = open(ctx)

      assert_receive {:telemetry, [:fermix, :computer_use, :session_start], _measurements,
                      %{session_id: "cua_" <> _rest}}

      :ok = SessionManager.end_scope(@scope)

      assert_raise KeyError, fn ->
        SessionManager.ensure_scope(ctx.config, turn(),
          scope: @scope,
          owner: ctx.owner,
          window_id: Double.window_id(),
          driver: Double.driver(ctx.world)
        )
      end
    end

    # Decision 6: the toggle is neither read nor changed. Off here, and the
    # scope binds regardless, because its session asks the helper alone.
    test "binds with the bound-window setting off", ctx do
      refute ctx.config.background?
      assert {:ok, _scope} = open(ctx)
    end

    test "a second open of the same scope is refused while it runs", ctx do
      assert {:ok, %{session: session}} = open(ctx)
      assert {:error, :scope_open} = open(ctx)
      assert {:ok, ^session} = SessionManager.scope_session(@scope)
    end

    test "a window the fresh listing does not show is refused, and no session is left", ctx do
      assert {:error, :window_not_listed} = open(ctx, turn(), window_id: 9)
      refute_received {:double_request, "select_target", _}
      assert :error = SessionManager.scope_session(@scope)
    end

    # The helper ends right after it answered `windows`, between two bind
    # steps: the open fails with the helper's fault, never by exiting its
    # caller, and the half-started session is gone.
    test "a helper that ends between two bind steps fails the open, and no session is left",
         ctx do
      Double.script(ctx.world, fn
        %{"action" => "windows"}, _n ->
          send(self(), {:compux_sidecar_exit, :probe, 1})
          :default

        _request, _n ->
          :default
      end)

      assert {:error, {:helper_fault, _reason}} = open(ctx)
      refute_received {:double_request, "select_target", _}
      assert :error = SessionManager.scope_session(@scope)
    end

    # A session that crashes under a bind step exits the step's call; the open
    # fails with that fault, never by exiting its caller.
    test "a session that ends under a bind step fails the open, never its caller", ctx do
      Double.script(ctx.world, fn
        %{"action" => "windows"}, _n -> {:block, :windows}
        _request, _n -> :default
      end)

      opening = Task.async(fn -> open(ctx) end)
      assert_receive {:double_blocked, :windows, worker}
      {:ok, session} = SessionManager.scope_session(@scope)
      ref = Process.monitor(session)
      Process.exit(session, :kill)
      assert_receive {:DOWN, ^ref, :process, ^session, :killed}

      assert {:error, {:helper_fault, :killed}} = Task.await(opening, @await_ms)
      send(worker, {:double_release, :windows, :default})
      refute_received {:double_request, "select_target", _}
    end

    test "is refused with Computer Use off, before any driver starts", ctx do
      off = Config.normalize(enabled: false)
      assert {:error, :not_enabled} = open(ctx, turn(), config: off)
      refute_received {:double_request, "hello", _}
    end

    test "is refused to an unattended turn and to a turn with no id", ctx do
      assert {:error, {:host_start_refused, :scheduled}} =
               open(ctx, turn(%{computer_use_origin: :scheduled}))

      assert {:error, :no_turn} = open(ctx, Map.delete(turn(), :session_id))
      refute_received {:double_request, "hello", _}
    end
  end

  # Decision 8: a call that ended and handed its tasks over takes the screen
  # from every turn of it, the scope's session included.
  test "the hand-over hold refuses the scope's session before any driver starts", ctx do
    calls = :"scope_session_handed_over_#{System.unique_integer([:positive])}"
    start_supervised!({HandedOverCalls, name: calls})
    :ok = HandedOverCalls.hold("live_call_88", calls)

    context = turn(%{voice_call_id: "live_call_88", handed_over_calls: calls})

    assert {:error, :handed_over} = open(ctx, context)
    refute_received {:double_request, "hello", _}
    assert :error = SessionManager.scope_session(@scope)
  end

  test "ends when its owner ends, and leaves the scope's key", ctx do
    assert {:ok, %{session: session}} = open(ctx)
    monitor = WatchedProcess.monitor!(session)

    :ok = stop_supervised(:owner)

    assert_receive {:DOWN, ^monitor, :process, ^session, :normal}
    assert :error = SessionManager.scope_session(@scope)
  end

  test "ends when told to, and a request after it reaches no helper", ctx do
    assert {:ok, %{session: session}} = open(ctx)
    monitor = Process.monitor(session)

    assert :ok = SessionManager.end_scope(@scope)

    assert_receive {:DOWN, ^monitor, :process, ^session, _reason}
    assert :error = SessionManager.scope_session(@scope)
    assert :ok = SessionManager.end_scope(@scope)
  end

  describe "the fence" do
    test "a request from another turn is refused at the session's door", ctx do
      assert {:ok, %{session: session}} = open(ctx)
      other = turn(%{session_id: "voice_delegation_102"})

      assert {:executed, _request, {:error, {:refused, :stale_turn}}} =
               Primitive.run(session, %{"action" => "elements", "scope" => "window"}, other)

      refute_received {:double_request, "elements", _}
    end

    test "a turn named after admission is refused on the dispatch path, after the idle wait",
         ctx do
      assert {:ok, %{session: session}} = open(ctx)
      reply = listing(session)
      Double.script(ctx.world, fn request, _n -> idle_hold(request) end)

      task = Task.async(fn -> toggle(session, reply, "Sidebar", false) end)

      assert_receive {:double_blocked, :idle, driver}
      assert :ok = Session.name_turn(session, "voice_delegation_102")
      send(driver, {:double_release, :idle, :default})

      assert {:executed, _request, {:error, {:refused, :stale_turn}}} =
               Task.await(task, @await_ms)

      refute_received {:double_request, "toggle", _}
      assert Double.state(ctx.world, :sidebar) == true
    end

    test "a pause moves the fence: a write waiting for the person is not sent", ctx do
      assert {:ok, %{session: session}} = open(ctx)
      reply = listing(session)
      Double.script(ctx.world, fn request, _n -> idle_hold(request) end)

      task = Task.async(fn -> toggle(session, reply, "Sidebar", false) end)
      assert_receive {:double_blocked, :idle, driver}

      assert :paused = Session.pause(session)
      send(driver, {:double_release, :idle, :default})

      assert {:executed, _request, {:error, {:refused, :stale_turn}}} =
               Task.await(task, @await_ms)

      refute_received {:double_request, "toggle", _}
      assert Double.state(ctx.world, :sidebar) == true
    end

    # The session ends with its owner while the worker it ends is still inside
    # the request: the worker finishes it on its own, after the session is gone,
    # and the fence the session's end moved refuses it there.
    test "the session's end moves the fence: a write waiting for the person is not sent", ctx do
      assert {:ok, %{session: session}} = open(ctx)
      reply = listing(session)
      Double.script(ctx.world, fn request, _n -> idle_hold(request) end)

      task = Task.async(fn -> toggle(session, reply, "Sidebar", false) end)
      assert_receive {:double_blocked, :idle, worker}
      session_down = WatchedProcess.monitor!(session)
      worker_down = Process.monitor(worker)

      :ok = stop_supervised(:owner)
      assert_receive {:DOWN, ^session_down, :process, ^session, :normal}, @await_ms
      assert {:executed, _request, {:error, :scope_ended}} = Task.await(task, @await_ms)

      send(worker, {:double_release, :idle, :default})
      assert_receive {:DOWN, ^worker_down, :process, ^worker, _reason}, @await_ms
      refute_received {:double_request, "toggle", _}
      assert Double.state(ctx.world, :sidebar) == true
    end

    # Control's end lets the window go through `end_scope`, with no turn
    # closed first (M119 design 06: an ended scope is revoked by ending its
    # session): a write of the cancelled task still waiting for the person
    # as the release begins is refused, and no input follows the release.
    test "the scope's end moves the fence: a write waiting as its release begins is not sent",
         ctx do
      assert {:ok, %{session: session}} = open(ctx)
      reply = listing(session)
      Double.script(ctx.world, fn request, _n -> idle_hold(request) end)
      Double.script_control(ctx.world, &release_hold/1)

      task = Task.async(fn -> toggle(session, reply, "Sidebar", false) end)
      assert_receive {:double_blocked, :idle, worker}
      session_down = Process.monitor(session)
      worker_down = Process.monitor(worker)

      ender = Task.async(fn -> SessionManager.end_scope(@scope) end)
      assert_receive {:double_blocked, :release, releaser}, @await_ms

      # The person goes idle only once the release has begun.
      send(worker, {:double_release, :idle, :default})
      send(releaser, {:double_release, :release, :default})
      assert_receive {:DOWN, ^worker_down, :process, ^worker, _reason}, @await_ms
      assert_receive {:DOWN, ^session_down, :process, ^session, _reason}, @await_ms
      assert :ok = Task.await(ender, @await_ms)
      # The session's backstop answer to the caller it never answered.
      assert {:executed, _request, {:error, {:helper_fault, :shutdown}}} =
               Task.await(task, @await_ms)

      refute_received {:double_request, "toggle", _}
      assert Double.state(ctx.world, :sidebar) == true
    end

    # One plan per revision: the task that ran under a turn closes it, and only
    # the next revision's turn admits work again.
    test "a closed turn admits nothing more, even named again; another turn's close changes nothing",
         ctx do
      assert {:ok, %{session: session}} = open(ctx)
      elements = %{"action" => "elements", "scope" => "window"}

      assert :ok = Session.close_turn(session, "voice_delegation_100")
      assert %{"elements" => [_ | _]} = listing(session)

      assert :ok = Session.close_turn(session, @turn)
      assert {:ok, %{turn: @turn, closed: true}} = Session.scope_status(session)
      sent = length(Double.actions(ctx.world))

      assert {:executed, _request, {:error, {:refused, :stale_turn}}} =
               Primitive.run(session, elements, turn())

      assert :ok = Session.name_turn(session, @turn)

      assert {:executed, _request, {:error, {:refused, :stale_turn}}} =
               Primitive.run(session, elements, turn())

      assert length(Double.actions(ctx.world)) == sent

      next = turn(%{session_id: "voice_delegation_102"})
      assert :ok = Session.name_turn(session, next.session_id)
      assert {:ok, %{closed: false}} = Session.scope_status(session)
      assert %{"elements" => [_ | _]} = listing(session, next)
    end

    test "a conversation's session has no fence to name", ctx do
      context = %{
        computer_use_origin: :interactive,
        conversation_key: {"cli", "c2", :root},
        session_id: "main-7"
      }

      {:ok, session} =
        SessionManager.ensure(ctx.config, context, driver: Double.driver(ctx.world))

      assert {:error, :not_a_scope} = Session.name_turn(session, "main-8")
      assert {:error, :not_a_scope} = Session.close_turn(session, "main-8")
      assert {:error, :not_a_scope} = Session.scope_status(session)
    end
  end

  describe "the task's budgets" do
    test "sixteen requests a turn, reads included; the same turn named again refreshes none",
         ctx do
      assert {:ok, %{session: session}} = open(ctx)
      next = turn(%{session_id: "voice_delegation_102"})
      assert :ok = Session.name_turn(session, next.session_id)

      for _ <- 1..Scope.max_requests(), do: listing(session, next)

      assert {:executed, _request, {:error, {:refused, :task_budget}}} =
               Primitive.run(session, %{"action" => "elements", "scope" => "window"}, next)

      assert :ok = Session.name_turn(session, next.session_id)

      assert {:executed, _request, {:error, {:refused, :task_budget}}} =
               Primitive.run(session, %{"action" => "elements", "scope" => "window"}, next)

      fresh = turn(%{session_id: "voice_delegation_103"})
      assert :ok = Session.name_turn(session, fresh.session_id)
      assert %{"elements" => [_ | _]} = listing(session, fresh)
    end

    test "four mutations a turn", ctx do
      assert {:ok, %{session: session}} = open(ctx)
      reply = listing(session)

      for on <- [false, true, false, true] do
        assert {:executed, _request, {:ok, %{outcome: :performed}}} =
                 toggle(session, reply, "Sidebar", on)
      end

      assert {:executed, _request, {:error, {:refused, :task_budget}}} =
               toggle(session, reply, "Sidebar", false)

      assert Double.state(ctx.world, :sidebar) == true
    end
  end

  describe "Stop" do
    test "sends the helper's barrier first, holds the turn and ends the session", ctx do
      assert {:ok, %{session: session}} = open(ctx)
      reply = listing(session)
      Double.script(ctx.world, fn request, _n -> toggle_hold(request) end)
      monitor = Process.monitor(session)

      task = Task.async(fn -> toggle(session, reply, "Sidebar", false) end)
      assert_receive {:double_blocked, :toggle, driver}

      assert :paused = SessionManager.stop_scope(@scope)
      assert_receive {:double_control, :pause}

      assert {:executed, _request, {:error, {:operator_stopped, :unknown}}} =
               Task.await(task, @await_ms)

      send(driver, {:double_release, :toggle, :default})
      assert_receive {:DOWN, ^monitor, :process, ^session, :normal}

      assert {:error, :operator_stopped} = OperatorStop.check({:computer_task, @scope}, @turn)
      assert {:error, :operator_stopped} = open(ctx)
    end

    # The fence moves before the barrier is asked for, so a write the worker
    # takes up while the helper has not acknowledged the barrier is refused.
    test "moves the fence before it asks for the barrier: a write waiting for the person is not sent",
         ctx do
      assert {:ok, %{session: session}} = open(ctx)
      reply = listing(session)
      Double.script(ctx.world, fn request, _n -> idle_hold(request) end)
      Double.script_control(ctx.world, &barrier_hold/1)

      task = Task.async(fn -> toggle(session, reply, "Sidebar", false) end)
      assert_receive {:double_blocked, :idle, worker}

      stop = Task.async(fn -> SessionManager.stop_scope(@scope) end)
      assert_receive {:double_blocked, :barrier, barrier}

      send(worker, {:double_release, :idle, :default})
      # The worker answers this only once the request it was running is over.
      _state = :sys.get_state(worker, @await_ms)
      refute_received {:double_request, "toggle", _}

      send(barrier, {:double_release, :barrier, :default})
      assert :paused = Task.await(stop, @await_ms)

      assert {:executed, _request, {:error, {:operator_stopped, :unknown}}} =
               Task.await(task, @await_ms)

      assert Double.state(ctx.world, :sidebar) == true
    end

    # The badge's Stop ends a scope's session saying so, so the owner watching
    # it (a call's window control) can tell the person's Stop from any other
    # end; the turn it last admitted is held, as on every surface.
    test "on the badge ends the session :operator_stopped and holds the turn", ctx do
      assert {:ok, %{session: session}} = open(ctx)
      _reply = listing(session)
      monitor = Process.monitor(session)

      send(session, {:operator_control, :stop})

      assert_receive {:DOWN, ^monitor, :process, ^session, {:shutdown, :operator_stopped}}
      assert {:error, :operator_stopped} = OperatorStop.check({:computer_task, @scope}, @turn)
    end

    test "with no scope running answers that there is none" do
      assert :no_session = SessionManager.stop_scope("scope-none")
    end
  end

  defp idle_hold(%{"action" => "idle_ms"}), do: {:block, :idle}
  defp idle_hold(_request), do: :default

  defp toggle_hold(%{"action" => "toggle"}), do: {:block, :toggle}
  defp toggle_hold(_request), do: :default

  defp barrier_hold(:pause), do: {:block, :barrier}
  defp barrier_hold(_control), do: :default

  defp release_hold(:release), do: {:block, :release}
  defp release_hold(_control), do: :default
end
