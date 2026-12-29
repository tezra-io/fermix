defmodule FermixCore.Realtime.WindowControlTest do
  @moduledoc """
  Window control in a call (M119 sections 04, 06 and 08; Realtime v7), as the
  call's session process holds it: the offer decided once at `call_ready`,
  the owner's list with ids good for one list, the scope bound, swapped and
  ended through S1b's scope session, every way control ends, Computer Use
  turned off mid-call, and the call's own end, which leaves nothing for the
  next call. The test process plays the session process: it holds the
  state, hands it each ask and each message, and reads the frames.

  Every helper reply is the window-control double's (`FermixTestSupport.
  WindowControlDouble`); nothing reaches a real helper. Every timer is read
  from the state and delivered by hand, and a Computer Use change is pushed
  by hand (`computer_use_changed/2`), as the config's apply pushes it. async:
  false, because the
  computer-use tree is one per VM, one test sets the Logger's level, and the
  prod compile probe sets Mix's environment.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.ComputerTask.SurfacePolicy
  alias FermixCore.ComputerUse.Config
  alias FermixCore.ComputerUse.SessionManager
  alias FermixCore.ComputerUse.Supervisor, as: CuSupervisor
  alias FermixCore.ComputerUse.WindowPicker
  alias FermixCore.Realtime.DeviceIdentity
  alias FermixCore.Realtime.Protocol
  alias FermixCore.Realtime.WindowControl
  alias FermixCore.Trace.TelemetryHandler
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.TestSourceScan
  alias FermixTestSupport.WindowControlDouble, as: Double

  @call_id "voice_live:52"
  @present %{targets?: true, target_modes: ["semantic", "visual"], indicator: :present}
  # How long a test waits for a message it is owed.
  @await_ms 10_000
  # Longer than any test: a timer this long never fires on its own, so the
  # test delivers it by hand.
  @never_ms 3_600_000
  @fixture_title "Window Control Fixture"
  @second_title "Order 4418"
  @fixture_target %{app: "WindowControlFixture", title: @fixture_title}
  @second_target %{app: "WindowControlFixture", title: @second_title}
  @policy_source "apps/fermix_core/lib/fermix_core/computer_task/surface_policy.ex"
  @policy_definition "defmodule FermixCore.ComputerTask.SurfacePolicy do"
  # A bounded wait for a state no message announces: 10 ms apart, 10 s in all.
  @wait_attempts 1_000

  setup do
    world = start_supervised!(Double.child_spec(self()))
    start_supervised!(CuSupervisor)

    computer_use =
      start_supervised!({Agent, fn -> Config.normalize(enabled: true) end}, id: :computer_use)

    %{world: world, computer_use: computer_use, scope: DeviceIdentity.generate_uuid()}
  end

  # --- the offer --------------------------------------------------------------------------

  describe "the offer" do
    test "stands only when every condition holds" do
      computer_use = Config.normalize(enabled: true)

      facts = %{
        asked?: true,
        macos?: true,
        computer_use: computer_use,
        policy: SurfacePolicy,
        binding: @present
      }

      assert WindowControl.offer(facts) == :offered
      assert WindowControl.offer(%{facts | asked?: false}) == {:withheld, :not_asked}
      assert WindowControl.offer(%{facts | macos?: false}) == {:withheld, :helper_unavailable}

      assert WindowControl.offer(%{facts | computer_use: Config.normalize(enabled: false)}) ==
               {:withheld, :computer_use_off}

      assert WindowControl.offer(%{facts | computer_use: %{computer_use | access: :strict}}) ==
               {:withheld, :computer_use_off}

      for binding <- [
            %{@present | targets?: false, target_modes: []},
            %{@present | indicator: :missing},
            %{@present | indicator: :unknown},
            # compux protocol 13: a helper that binds no window semantic (X11,
            # or a macOS without the private window-id function) is not offered,
            # and window control has no visual path to fall back on.
            %{@present | target_modes: ["visual"]},
            %{@present | target_modes: []}
          ] do
        assert WindowControl.offer(%{facts | binding: binding}) ==
                 {:withheld, :helper_unavailable}
      end
    end

    # Nothing polls Computer Use: the offer moves only when a change is
    # pushed (`computer_use_changed/2`), and there is no knob for a poll.
    test "is call_ready's true, decided once, and moved only by a pushed change", ctx do
      wc = control(ctx)
      assert wc.offer == :undecided

      {wc, true} = WindowControl.decide(wc)
      assert wc.offer == :offered
      refute Map.has_key?(wc, :recheck)
      assert_raise ArgumentError, fn -> control(ctx, deps: [recheck_ms: 2_000]) end

      Agent.update(ctx.computer_use, &%{&1 | enabled?: false})
      assert {^wc, true} = WindowControl.decide(wc)
      refute_received {:window_control, _event}

      assert {%{offer: {:withdrawn, :computer_use_off}}, []} = changed(wc)
    end

    test "withheld is said once in the log, in closed words", ctx do
      previous = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous) end)
      Agent.update(ctx.computer_use, &%{&1 | enabled?: false})

      {{wc, nil}, log} = with_log([level: :info], fn -> WindowControl.decide(control(ctx)) end)
      assert log =~ "window control is not offered on this call (computer_use_off)"

      {{_wc, nil}, again} = with_log([level: :info], fn -> WindowControl.decide(wc) end)
      refute again =~ "window control"

      {{_wc, nil}, unasked} =
        with_log([level: :info], fn -> WindowControl.decide(control(ctx, asked: false)) end)

      refute unasked =~ "window control"
    end

    # M119 P13: a helper that cannot take control says which of its facts
    # failed, in fixed words.
    test "a helper withheld names the fact that failed", ctx do
      previous = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous) end)

      for {deps, words} <- [
            {[macos?: false], "helper_unavailable: not macOS"},
            {[binding: fn -> %{@present | targets?: false, target_modes: []} end],
             "helper_unavailable: binds no window)"},
            {[binding: fn -> %{@present | indicator: :missing} end],
             "helper_unavailable: indicator_missing"},
            {[binding: fn -> %{@present | target_modes: ["visual"]} end],
             "helper_unavailable: binds no window by its controls alone"}
          ] do
        {{_wc, nil}, log} =
          with_log([level: :info], fn -> WindowControl.decide(control(ctx, deps: deps)) end)

        assert log =~ "window control is not offered on this call (#{words}", log
      end
    end

    test "never stands for a call that is not the Mac's own, or did not ask", ctx do
      for endpoint <- [{:phone, "p-31"}, {:accessory, "a-31"}, {:computer, "c-31"}] do
        assert {wc, nil} = WindowControl.decide(control(ctx, endpoint: endpoint))
        assert wc.offer == {:withheld, :not_asked}
      end

      assert {wc, nil} = WindowControl.decide(control(ctx, asked: false))
      assert wc.offer == {:withheld, :not_asked}
    end

    test "never stands with Computer Use off, looking only, a helper without its badge, or off macOS",
         ctx do
      Agent.update(ctx.computer_use, &%{&1 | access: :strict})
      assert {%{offer: {:withheld, :computer_use_off}}, nil} = WindowControl.decide(control(ctx))

      Agent.update(ctx.computer_use, &%{&1 | access: :standard, enabled?: false})
      assert {%{offer: {:withheld, :computer_use_off}}, nil} = WindowControl.decide(control(ctx))

      Agent.update(ctx.computer_use, &%{&1 | enabled?: true})
      missing = fn -> %{@present | indicator: :missing} end

      assert {%{offer: {:withheld, :helper_unavailable}}, nil} =
               WindowControl.decide(control(ctx, deps: [binding: missing]))

      assert {%{offer: {:withheld, :helper_unavailable}}, nil} =
               WindowControl.decide(control(ctx, deps: [macos?: false]))
    end

    test "a release build offers it, and lists Finder's windows but never the fixture's", ctx do
      probe = policy_compiled_for(:prod)

      finder = %{
        "id" => 88,
        "app" => "Finder",
        "title" => "Quarterly plan.pdf Info",
        "focused" => false,
        "identity" => %{"bundle_id" => "com.apple.finder", "team_id" => nil, "apple" => true}
      }

      Double.update(ctx.world, &%{&1 | windows: [finder]})

      assert {wc, true} = WindowControl.decide(control(ctx, deps: [policy: probe]))
      assert wc.offer == :offered

      assert {:ok, [%{helper_id: 88, app: "Finder", title: "Quarterly plan.pdf Info"}]} =
               WindowPicker.list(driver: Double.driver(ctx.world), policy: probe)
    end

    test "an ask on a call that does not offer it is answered, and reaches no helper", ctx do
      {wc, nil} = WindowControl.decide(control(ctx, deps: [macos?: false]))

      assert {wc, [%{type: "window_list", reason: "helper_unavailable"}]} =
               WindowControl.ask(wc, :list, false)

      assert {_wc, [%{type: "window_control", on: false, reason: "helper_unavailable"}]} =
               WindowControl.ask(wc, {:on, "an id never sent"}, false)

      assert Double.actions(ctx.world) == []
    end
  end

  # --- the list ---------------------------------------------------------------------------

  describe "the list" do
    test "is read afresh for each ask, its ids good for that list alone", ctx do
      wc = offered(ctx)
      {wc, frame} = list(wc)

      assert frame == %{
               type: "window_list",
               windows: [%{id: id(wc, 1, 1), app: "WindowControlFixture", title: @fixture_title}]
             }

      {wc, frame} = list(wc)
      assert [%{id: fresh}] = frame.windows
      assert fresh == id(wc, 2, 1)
      assert byte_size(fresh) <= Protocol.window_id_max_bytes()
      assert Double.actions(ctx.world) == ["probe", "windows", "probe", "windows"]

      for stale <- [id(wc, 1, 1), "an id never sent"] do
        assert {_wc, [frame]} = WindowControl.ask(wc, {:on, stale}, false)
        assert frame == %{type: "window_control", on: false, reason: "window_gone"}
      end

      refute "select_target" in Double.actions(ctx.world)
    end

    # A random prefix per call: an id an earlier call sent never picks a
    # window in this one.
    test "ids are good for one call alone", ctx do
      earlier = offered(ctx)
      {earlier, frame} = list(earlier)
      assert [%{id: stale}] = frame.windows
      WindowControl.end_call(earlier)

      wc = offered(%{ctx | scope: DeviceIdentity.generate_uuid()})
      {wc, frame} = list(wc)
      assert [%{id: fresh}] = frame.windows
      refute fresh == stale

      assert {_wc, [%{type: "window_control", on: false, reason: "window_gone"}]} =
               WindowControl.ask(wc, {:on, stale}, false)

      refute "select_target" in Double.actions(ctx.world)
    end

    test "says why there is none", ctx do
      Double.update(ctx.world, &%{&1 | screen_capture: false})
      {_wc, frame} = list(offered(ctx))

      assert frame == %{type: "window_list", reason: "screen_recording_missing"}
    end

    test "a list the helper does not finish in time is given up, its task ended", ctx do
      Double.script(ctx.world, fn
        %{"action" => "windows"}, 1 -> {:block, :slow_list}
        _request, _count -> :default
      end)

      {wc, []} = WindowControl.ask(offered(ctx), :list, false)
      assert_receive {:double_blocked, :slow_list, _driver}, @await_ms
      %{token: token, pid: task, timer: {timer, token}} = wc.op
      Process.cancel_timer(timer)
      task_ref = Process.monitor(task)

      {{wc, frames}, _log} =
        with_log(fn ->
          WindowControl.message(wc, {:window_control, {:deadline, token}}, false)
        end)

      assert frames == [%{type: "window_list", reason: "helper_unavailable"}]
      assert wc.op == nil
      assert_receive {:DOWN, ^task_ref, :process, ^task, :killed}
      {wc, frame} = list(wc)
      assert [%{id: fresh}] = frame.windows
      assert fresh == id(wc, 1, 1)
    end

    test "asks wait their turn, in order, and past four waiting one is answered at once",
         ctx do
      Double.script(ctx.world, fn
        %{"action" => "windows"}, 1 -> {:block, :first_list}
        _request, _count -> :default
      end)

      {wc, []} = WindowControl.ask(offered(ctx), :list, false)
      assert_receive {:double_blocked, :first_list, driver}, @await_ms

      wc =
        Enum.reduce([:list, :off, :list, :list], wc, fn ask, wc ->
          {wc, []} = WindowControl.ask(wc, ask, false)
          wc
        end)

      assert {wc, [%{type: "window_list", reason: "helper_unavailable"}]} =
               WindowControl.ask(wc, :list, false)

      send(driver, {:double_release, :first_list, :default})

      {wc, [first]} = answer(wc)
      {wc, [second, ended]} = answer(wc)
      {wc, [third]} = answer(wc)
      {wc, [fourth]} = answer(wc)

      assert Enum.map([first, second, third, fourth], fn %{windows: [%{id: id}]} -> id end) ==
               Enum.map(1..4, &id(wc, &1, 1))

      assert ended == %{type: "window_control", on: false, reason: "ended"}
    end
  end

  # --- control ----------------------------------------------------------------------------

  describe "control" do
    test "starts on the window picked, and ends when asked", ctx do
      {wc, session} = controlling(ctx)
      assert wc.control.target == @fixture_target
      assert Double.actions(ctx.world) |> Enum.count(&(&1 == "select_target")) == 1
      ref = Process.monitor(session)

      {wc, []} = WindowControl.ask(wc, :off, false)
      {wc, [frame]} = answer(wc)

      assert frame == %{type: "window_control", on: false, reason: "ended"}
      assert_receive {:DOWN, ^ref, :process, ^session, _reason}
      assert :error = SessionManager.scope_session(ctx.scope)

      assert {_wc, [%{type: "window_control", on: false, reason: "ended"}]} =
               WindowControl.ask(wc, :off, false)
    end

    test "a second pick swaps, the first window let go and its end not told", ctx do
      second_window_binds(ctx.world)
      {wc, first} = controlling(ctx)
      ref = Process.monitor(first)

      {wc, []} = WindowControl.ask(wc, {:on, id(wc, 1, 2)}, false)
      {wc, [frame]} = answer(wc)

      assert frame == %{type: "window_control", on: true, target: @second_target}
      assert_receive {:DOWN, ^ref, :process, ^first, _reason}
      assert {:ok, second} = SessionManager.scope_session(ctx.scope)
      assert second != first
      refute_received {:window_control, _ref, :process, ^first, _reason}

      # The window already controlled stays so, and no helper is asked.
      assert {_wc, [^frame]} = WindowControl.ask(wc, {:on, id(wc, 1, 2)}, false)
      assert Double.actions(ctx.world) |> Enum.count(&(&1 == "select_target")) == 2
    end

    test "is not picked while a task is running or waiting, and stays on its target", ctx do
      wc = offered(ctx)
      {wc, _frame} = list(wc)

      assert {wc, [%{type: "window_control", on: false, reason: "busy"}]} =
               WindowControl.ask(wc, {:on, id(wc, 1, 1)}, true)

      refute "select_target" in Double.actions(ctx.world)

      {wc, []} = WindowControl.ask(wc, {:on, id(wc, 1, 1)}, false)
      {wc, [_on]} = answer(wc)
      {wc, _frame} = list(wc)

      assert {_wc, [frame]} = WindowControl.ask(wc, {:on, id(wc, 2, 1)}, true)
      assert frame == %{type: "window_control", on: true, target: @fixture_target, reason: "busy"}
    end

    # Control starts only with both task slots empty (M119 §06). No window is
    # controlled while one is being bound, so a task the voice raises then
    # runs as ordinary work: the bind it outlasts is refused as it is done.
    test "a bind done while a task runs or waits is refused, its window let go", ctx do
      wc = offered(ctx)
      {wc, _frame} = list(wc)
      {wc, []} = WindowControl.ask(wc, {:on, id(wc, 1, 1)}, false)
      {wc, [frame]} = answer(wc, true)

      assert frame == %{type: "window_control", on: false, reason: "busy"}
      assert WindowControl.scope(wc) == nil

      # The window just bound is let go, saying nothing more.
      {wc, []} = answer(wc, true)
      assert wc.op == nil and wc.control == nil
      assert :error = SessionManager.scope_session(ctx.scope)
    end

    test "a swap done while a task runs or waits ends control, both windows let go", ctx do
      second_window_binds(ctx.world)
      {wc, first} = controlling(ctx)
      first_ref = Process.monitor(first)

      {wc, []} = WindowControl.ask(wc, {:on, id(wc, 1, 2)}, false)
      {wc, [frame]} = answer(wc, true)

      assert frame == %{type: "window_control", on: false, reason: "busy"}
      assert_receive {:DOWN, ^first_ref, :process, ^first, _reason}

      {wc, []} = answer(wc, true)
      assert wc.op == nil and wc.control == nil
      assert :error = SessionManager.scope_session(ctx.scope)
    end

    test "a window gone before it is bound is refused, and leaves no scope", ctx do
      wc = offered(ctx)
      {wc, _frame} = list(wc)
      Double.update(ctx.world, &%{&1 | app: "Invented Notes"})

      {wc, []} = WindowControl.ask(wc, {:on, id(wc, 1, 1)}, false)
      {_wc, [frame]} = answer(wc)

      assert frame == %{type: "window_control", on: false, reason: "app_not_approved"}
      assert :error = SessionManager.scope_session(ctx.scope)
    end

    test "a bind the helper does not finish in time is given up, and the scope let go", ctx do
      Double.script(ctx.world, fn
        %{"action" => "select_target"}, 1 -> {:block, :slow_bind}
        _request, _count -> :default
      end)

      wc = offered(ctx)
      {wc, _frame} = list(wc)
      {wc, []} = WindowControl.ask(wc, {:on, id(wc, 1, 1)}, false)
      assert_receive {:double_blocked, :slow_bind, worker}, @await_ms
      %{token: token, timer: {timer, token}} = wc.op
      Process.cancel_timer(timer)

      capture_log(fn ->
        {wc, frames} = WindowControl.message(wc, {:window_control, {:deadline, token}}, false)
        assert frames == [%{type: "window_control", on: false, reason: "helper_unavailable"}]
        send(worker, {:double_release, :slow_bind, :default})
        {wc, []} = answer(wc)
        assert wc.op == nil and wc.control == nil
      end)

      assert :error = SessionManager.scope_session(ctx.scope)
    end

    # The deadline can kill a bind whose start of the scope's session is
    # already in the session supervisor's mailbox: the session starts after
    # the bind was given up and its scope let go. Every bind lets the scope go
    # first, so the next pick ends it and binds.
    test "a session started after its bind was given up is ended by the next pick", ctx do
      wc = offered(ctx)
      {wc, _frame} = list(wc)
      sessions = GenServer.whereis(CuSupervisor.session_supervisor())
      :ok = :sys.suspend(sessions)
      {wc, []} = WindowControl.ask(wc, {:on, id(wc, 1, 1)}, false)

      wait_until(fn ->
        match?({:message_queue_len, n} when n > 0, Process.info(sessions, :message_queue_len))
      end)

      %{token: token, timer: {timer, token}} = wc.op
      Process.cancel_timer(timer)

      {{wc, frames}, _log} =
        with_log(fn ->
          WindowControl.message(wc, {:window_control, {:deadline, token}}, false)
        end)

      assert frames == [%{type: "window_control", on: false, reason: "helper_unavailable"}]
      {wc, []} = answer(wc)
      assert :error = SessionManager.scope_session(ctx.scope)

      :ok = :sys.resume(sessions)
      _state = :sys.get_state(sessions)
      assert {:ok, orphan} = SessionManager.scope_session(ctx.scope)
      ref = Process.monitor(orphan)

      {wc, _frame} = list(wc)
      {wc, []} = WindowControl.ask(wc, {:on, id(wc, 2, 1)}, false)
      {wc, [frame]} = answer(wc)

      assert frame == %{type: "window_control", on: true, target: @fixture_target}
      assert_receive {:DOWN, ^ref, :process, ^orphan, _reason}
      WindowControl.end_call(wc)
    end

    # A swap lets the first window go before it binds; one that cannot even
    # start leaves the first window's session to the next pick, which ends it.
    test "a swap that cannot start is answered, and the next pick binds", ctx do
      tasks = start_supervised!({Task.Supervisor, max_children: 1}, id: :window_control_tasks)
      second_window_binds(ctx.world)
      {wc, first} = controlling(ctx, deps: [task_supervisor: tasks])
      wait_until(fn -> Task.Supervisor.children(tasks) == [] end)
      {:ok, hog} = Task.Supervisor.start_child(tasks, fn -> receive(do: (:go -> :ok)) end)

      {{wc, frames}, _log} =
        with_log(fn -> WindowControl.ask(wc, {:on, id(wc, 1, 2)}, false) end)

      assert frames == [%{type: "window_control", on: false, reason: "helper_unavailable"}]
      hog_ref = Process.monitor(hog)
      send(hog, :go)
      assert_receive {:DOWN, ^hog_ref, :process, ^hog, :normal}
      ref = Process.monitor(first)

      {wc, _frame} = list(wc)
      {wc, []} = WindowControl.ask(wc, {:on, id(wc, 2, 2)}, false)
      {wc, [frame]} = answer(wc)

      assert frame == %{type: "window_control", on: true, target: @second_target}
      assert_receive {:DOWN, ^ref, :process, ^first, _reason}
      WindowControl.end_call(wc)
    end
  end

  # --- the endings ------------------------------------------------------------------------

  describe "an ending" do
    test "the badge's Stop is stopped, and a fresh pick is the owner's new request", ctx do
      {wc, session} = controlling(ctx)

      {{wc, [frame]}, _log} =
        with_log(fn ->
          send(session, {:operator_control, :stop})
          answer(wc)
        end)

      assert frame == %{type: "window_control", on: false, reason: "stopped"}
      assert wc.control == nil

      {wc, _frame} = list(wc)
      {wc, []} = WindowControl.ask(wc, {:on, id(wc, 2, 1)}, false)
      assert {_wc, [%{on: true, target: @fixture_target}]} = answer(wc)
    end

    test "a session that ends any other way is the helper's, logged without the window",
         ctx do
      {wc, session} = controlling(ctx)

      {{_wc, frames}, log} =
        with_log(fn ->
          Process.exit(session, :kill)
          answer(wc)
        end)

      assert frames == [%{type: "window_control", on: false, reason: "helper_unavailable"}]
      assert log =~ "the controlled window's session ended (killed)"
      refute log =~ @fixture_title
    end

    test "the window closing under a task is window_closed", ctx do
      {wc, session} = controlling(ctx)
      ref = Process.monitor(session)

      {wc, []} = WindowControl.window_closed(wc, false)
      {wc, [frame]} = answer(wc)

      assert frame == %{type: "window_control", on: false, reason: "window_closed"}
      assert_receive {:DOWN, ^ref, :process, ^session, _reason}
      assert {^wc, []} = WindowControl.window_closed(wc, false)
    end

    test "Computer Use turned off ends control and withdraws the offer for the call", ctx do
      {wc, session} = controlling(ctx)
      ref = Process.monitor(session)
      Agent.update(ctx.computer_use, &%{&1 | enabled?: false})

      {wc, []} = changed(wc)
      {wc, [frame]} = answer(wc)

      assert frame == %{type: "window_control", on: false, reason: "computer_use_off"}
      assert_receive {:DOWN, ^ref, :process, ^session, _reason}
      assert wc.offer == {:withdrawn, :computer_use_off}

      Agent.update(ctx.computer_use, &%{&1 | enabled?: true})
      assert {^wc, []} = changed(wc)

      assert {wc, [%{type: "window_list", reason: "computer_use_off"}]} =
               WindowControl.ask(wc, :list, false)

      assert {_wc, [%{type: "window_control", on: false, reason: "computer_use_off"}]} =
               WindowControl.ask(wc, {:on, id(wc, 1, 1)}, false)
    end

    test "Computer Use turned to look only withdraws the offer, silently with nothing on",
         ctx do
      wc = offered(ctx)
      assert {^wc, []} = changed(wc)

      Agent.update(ctx.computer_use, &%{&1 | access: :strict})
      {wc, frames} = changed(wc)

      assert frames == []
      assert wc.offer == {:withdrawn, :computer_use_off}
      refute_received {:window_control, _event}
    end

    # The window closed under a task while a list was being read: the release
    # waits behind the list. Computer Use turned off answers the list and
    # keeps that release, with its ending, so the window is let go and said.
    test "Computer Use turned off keeps a waiting release and its ending", ctx do
      {wc, session} = controlling(ctx)
      ref = Process.monitor(session)

      Double.script(ctx.world, fn
        %{"action" => "windows"}, _count -> {:block, :slow_list}
        _request, _count -> :default
      end)

      {wc, []} = WindowControl.ask(wc, :list, false)
      assert_receive {:double_blocked, :slow_list, _driver}, @await_ms
      {wc, []} = WindowControl.window_closed(wc, true)

      Agent.update(ctx.computer_use, &%{&1 | enabled?: false})
      {wc, frames} = changed(wc)
      assert frames == [%{type: "window_list", reason: "computer_use_off"}]

      {wc, [frame]} = answer(wc)
      assert frame == %{type: "window_control", on: false, reason: "window_closed"}
      assert_receive {:DOWN, ^ref, :process, ^session, _reason}
      assert wc.op == nil and wc.queue == [] and wc.control == nil
      assert :error = SessionManager.scope_session(ctx.scope)
    end

    # The same with the release already running: it runs on and says its end.
    test "Computer Use turned off lets a running release finish and say its end", ctx do
      {wc, session} = controlling(ctx)
      ref = Process.monitor(session)

      Double.script_control(ctx.world, fn
        :release -> {:block, :slow_release}
        _other -> :default
      end)

      {wc, []} = WindowControl.window_closed(wc, false)
      assert_receive {:double_blocked, :slow_release, releaser}, @await_ms

      Agent.update(ctx.computer_use, &%{&1 | enabled?: false})
      {wc, frames} = changed(wc)
      assert frames == []

      send(releaser, {:double_release, :slow_release, :default})
      {wc, [frame]} = answer(wc)
      assert frame == %{type: "window_control", on: false, reason: "window_closed"}
      assert_receive {:DOWN, ^ref, :process, ^session, _reason}
      assert wc.op == nil and wc.queue == [] and wc.control == nil
    end

    test "the call's end ends control first, says nothing, and leaves nothing behind", ctx do
      {wc, session} = controlling(ctx)
      ref = Process.monitor(session)

      wc = WindowControl.end_call(wc)

      assert_receive {:DOWN, ^ref, :process, ^session, _reason}
      assert :error = SessionManager.scope_session(ctx.scope)
      assert %{offer: :ended, control: nil, op: nil, ids: ids} = wc
      assert ids == %{}
      assert WindowControl.end_call(wc) == wc
      refute_received {:window_control, _event}

      assert {_wc, [%{type: "window_list", reason: "helper_unavailable"}]} =
               WindowControl.ask(wc, :list, false)

      next = offered(%{ctx | scope: DeviceIdentity.generate_uuid()})
      assert next.control == nil
      {next, frame} = list(next)
      assert [%{id: fresh}] = frame.windows
      assert fresh == id(next, 1, 1)
    end

    test "a call that ends mid-bind leaves no scope", ctx do
      Double.script(ctx.world, fn
        %{"action" => "select_target"}, 1 -> {:block, :slow_bind}
        _request, _count -> :default
      end)

      wc = offered(ctx)
      {wc, _frame} = list(wc)
      {wc, []} = WindowControl.ask(wc, {:on, id(wc, 1, 1)}, false)
      assert_receive {:double_blocked, :slow_bind, worker}, @await_ms
      task_ref = Process.monitor(wc.op.pid)

      capture_log(fn ->
        assert %{offer: :ended, op: nil} = WindowControl.end_call(wc)
        send(worker, {:double_release, :slow_bind, :default})
      end)

      assert_receive {:DOWN, ^task_ref, :process, _task, :killed}
      assert :error = SessionManager.scope_session(ctx.scope)
    end
  end

  describe "the reasons" do
    test "are one closed set, each with its sentence" do
      assert WindowControl.reasons() ==
               ~w(ended window_gone app_not_approved busy window_closed stopped
                  computer_use_off helper_unavailable screen_recording_missing)a

      for reason <- WindowControl.reasons() do
        sentence = WindowControl.sentence(reason)
        assert is_binary(sentence) and String.ends_with?(sentence, ".")
      end

      assert_raise FunctionClauseError, fn -> WindowControl.sentence(:cancelled) end
    end
  end

  # --- what is kept -----------------------------------------------------------------------

  describe "a window's title" do
    test "reaches no log line, no trace and no crash report", ctx do
      previous = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: previous) end)
      prefix = "window-control-test-#{System.unique_integer([:positive])}"
      :ok = TelemetryHandler.attach(trace_server: self(), handler_prefix: prefix)
      on_exit(fn -> TelemetryHandler.detach(prefix) end)
      second_window_binds(ctx.world)

      log =
        capture_log([level: :debug], fn ->
          {wc, first} = controlling(ctx)
          {wc, []} = WindowControl.ask(wc, {:on, id(wc, 1, 2)}, false)
          {wc, [_on]} = answer(wc)
          send(self(), {:printed, inspect(WindowControl.printable(wc)), first})
          {:ok, second} = SessionManager.scope_session(ctx.scope)
          send(second, {:operator_control, :stop})
          {wc, [_stopped]} = answer(wc)
          WindowControl.end_call(wc)
        end)

      assert_received {:printed, printed, _first}
      traced = traced_rows()
      assert traced != [], "the scope sessions traced nothing, so this proves nothing"

      window = Map.put(@fixture_target, :helper_id, 4242)
      done = {:window_control, {:done, make_ref(), {:ok, [window]}}}
      reported = inspect(WindowControl.printable_message(done))

      for title <- [@fixture_title, @second_title],
          text <- [log, inspect(traced), printed, reported],
          do: refute(text =~ title)
    end

    test "is not in the scope's own session's status", ctx do
      {wc, session} = controlling(ctx)
      status = inspect(:sys.get_status(session), limit: :infinity, printable_limit: :infinity)

      refute status =~ @fixture_title
      assert status =~ "redacted"
      WindowControl.end_call(wc)
    end
  end

  # --- the trace --------------------------------------------------------------------------

  describe "the scope's session" do
    # Its lifecycle rows correlate with the call that opened it, by the
    # call's own id, as every run the call starts does.
    test "carries the call's id as its parent session", ctx do
      TelemetryCapture.attach([[:fermix, :computer_use, :session_start]],
        parent_session: @call_id
      )

      {wc, _session} = controlling(ctx)

      assert_receive {:telemetry, [:fermix, :computer_use, :session_start], _measurements,
                      %{session_id: "cua_" <> _rest}}

      WindowControl.end_call(wc)
    end
  end

  # --- helpers ----------------------------------------------------------------------------

  defp control(ctx, opts \\ []) do
    deps =
      Keyword.merge(
        [
          computer_use: fn -> Agent.get(ctx.computer_use, & &1) end,
          binding: fn -> @present end,
          macos?: true,
          driver: Double.driver(ctx.world),
          list_deadline_ms: @never_ms,
          bind_deadline_ms: @never_ms
        ],
        Keyword.get(opts, :deps, [])
      )

    WindowControl.new(
      endpoint: Keyword.get(opts, :endpoint, :desktop),
      scope: ctx.scope,
      call_id: @call_id,
      window_control: Keyword.get(opts, :asked, true),
      window_control_deps: deps
    )
  end

  defp offered(ctx, opts \\ []) do
    {wc, true} = WindowControl.decide(control(ctx, opts))
    wc
  end

  # The id window `n` of list `list` has in this call.
  defp id(wc, list, n), do: "#{wc.prefix}-#{list}-#{n}"

  # The frames the next message of window control's own asks to send: a
  # helper task's answer or end, or a scope session's end.
  defp answer(wc, busy? \\ false) do
    receive do
      {:window_control, _event} = message ->
        WindowControl.message(wc, message, busy?)

      {:window_control, _ref, :process, _pid, _why} = message ->
        WindowControl.message(wc, message, busy?)
    after
      @await_ms -> flunk("window control was owed a message")
    end
  end

  defp list(wc) do
    {wc, []} = WindowControl.ask(wc, :list, false)
    {wc, [frame]} = answer(wc)
    {wc, frame}
  end

  # Control of the fixture's window, picked from the first list.
  defp controlling(ctx, opts \\ []) do
    wc = offered(ctx, opts)
    {wc, _frame} = list(wc)
    {wc, []} = WindowControl.ask(wc, {:on, id(wc, 1, 1)}, false)
    {wc, [frame]} = answer(wc)
    assert frame == %{type: "window_control", on: true, target: @fixture_target}
    assert {:ok, session} = SessionManager.scope_session(ctx.scope)
    {wc, session}
  end

  # A Computer Use change pushed to the call, as the config's apply pushes it.
  defp changed(wc) do
    {result, _log} = with_log(fn -> WindowControl.computer_use_changed(wc, false) end)
    result
  end

  defp wait_until(check), do: wait_until(check, @wait_attempts)

  defp wait_until(check, attempts) when attempts > 0 do
    if check.() do
      :ok
    else
      Process.sleep(10)
      wait_until(check, attempts - 1)
    end
  end

  defp wait_until(_check, 0), do: flunk("the state waited for never came")

  # A second window of the fixture's app the helper lists, and binds.
  defp second_window_binds(world) do
    second = %{
      "id" => 77,
      "app" => "WindowControlFixture",
      "title" => @second_title,
      "identity" => nil
    }

    Double.update(world, &%{&1 | windows: [second]})

    Double.script(world, fn
      %{"action" => "select_target", "window_id" => 77}, _count ->
        {:reply,
         {:ok,
          %{
            "target_id" => "t-2",
            "window_id" => 77,
            "app" => "WindowControlFixture",
            "title" => @second_title,
            "identity" => nil,
            "target_mode" => "semantic",
            "methods" => ["ax"],
            "ax_binding" => "bound",
            "children" => []
          }}}

      _request, _count ->
        :default
    end)
  end

  defp traced_rows(rows \\ []) do
    receive do
      {:"$gen_cast", {:record, type, agent, data}} -> traced_rows([{type, agent, data} | rows])
    after
      0 -> Enum.reverse(rows)
    end
  end

  defp policy_compiled_for(build) do
    probe = Module.concat(__MODULE__, "#{build}_policy_probe" |> Macro.camelize())
    source = TestSourceScan.read!(Path.join(TestSourceScan.umbrella_root(), @policy_source))
    renamed = String.replace(source, @policy_definition, "defmodule #{inspect(probe)} do")
    assert renamed != source, "#{@policy_source} no longer defines #{@policy_definition}"

    previous = Mix.env()
    Mix.env(build)

    {modules, diagnostics} =
      try do
        Code.with_diagnostics(fn -> Code.compile_string(renamed, "window_control_probe.ex") end)
      after
        Mix.env(previous)
      end

    assert diagnostics == []
    assert [{^probe, _binary}] = modules

    on_exit(fn ->
      :code.purge(probe)
      :code.delete(probe)
    end)

    probe
  end
end
