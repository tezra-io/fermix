defmodule FermixCore.ComputerTask.ExecutorTest do
  @moduledoc """
  The window-control executor (M119 section 05, "How one request runs",
  "Limits for the first trial"; section 06, Stop and the fence) end to end on
  a scope's own session, against the window-control double: admit, offer,
  plan, resolve each goal fresh, act, verify, and the outcome it is spoken as.

  Every reply is the double's (`FermixTestSupport.WindowControlDouble`), the
  clock is the test's own, and nothing reaches a real helper or a provider.
  async: false, because the computer-use tree is one per VM.
  """

  use ExUnit.Case, async: false

  alias FermixCore.ComputerTask.Executor
  alias FermixCore.ComputerTask.Outcome
  alias FermixCore.ComputerUse.CaptureHealth
  alias FermixCore.ComputerUse.Config
  alias FermixCore.ComputerUse.InputOwner
  alias FermixCore.ComputerUse.OperatorStop
  alias FermixCore.ComputerUse.Primitive
  alias FermixCore.ComputerUse.Scope
  alias FermixCore.ComputerUse.Session
  alias FermixCore.ComputerUse.SessionManager
  alias FermixCore.ComputerUse.Supervisor, as: CuSupervisor
  alias FermixCore.ComputerUse.TaskDeadline
  alias FermixCore.ComputerUse.WindowPicker
  alias FermixCore.Realtime.HandedOverCalls
  alias FermixTestSupport.WindowControlDouble, as: Double

  defmodule LostSeat do
    @moduledoc "An input seat whose holder cannot be established: it ends on every call."
    use GenServer

    def start_link(name), do: GenServer.start_link(__MODULE__, nil, name: name)

    @impl true
    def init(nil), do: {:ok, nil}

    @impl true
    def handle_call(_request, _from, state), do: {:stop, :seat_lost, state}
  end

  @scope "scope-2c9e"
  @admission_ms 12_000

  # How long a test waits for a task it is owed an answer by.
  @await_ms 10_000

  # The world and the owner first, so the sessions end before them and a
  # session's teardown still reaches its helper.
  setup do
    world = start_supervised!(Double.child_spec(self()))
    owner = start_supervised!(%{id: :owner, start: {Agent, :start_link, [fn -> nil end]}})
    clock = start_supervised!(%{id: :clock, start: {Agent, :start_link, [fn -> 0 end]}})
    start_supervised!(CuSupervisor)
    config = Config.normalize(enabled: true)

    {:ok, opened} =
      SessionManager.ensure_scope(config, turn("voice_delegation_100"),
        scope: @scope,
        owner: owner,
        window_id: Double.window_id(),
        parent_session: "voice_live:61",
        driver: Double.driver(world)
      )

    drain_requests()
    %{config: config, world: world, clock: clock, session: opened.session, generation: 1}
  end

  defp turn(id, extra \\ %{}) do
    Map.merge(
      %{computer_use_origin: :voice, session_id: id, agent_name: "main", source_trust: :operator},
      extra
    )
  end

  # One task as the call runs it: the owner names the revision's turn on the
  # scope, then the executor runs under it.
  defp task(ctx, instruction, opts \\ []) do
    id = Keyword.get(opts, :turn, "voice_delegation_#{System.unique_integer([:positive])}")
    :ok = SessionManager.name_turn(@scope, id)
    run(ctx, instruction, id, opts)
  end

  defp run(ctx, instruction, id, opts) do
    handle = %{scope: @scope, generation: ctx.generation}
    handle = Map.merge(handle, Keyword.get(opts, :handle, %{}))
    context = turn(id, Map.put(Keyword.get(opts, :context, %{}), :computer_task_scope, handle))
    now = Keyword.get(opts, :now_ms, fn -> Agent.get(ctx.clock, & &1) end)

    Executor.run(instruction, context,
      config: Keyword.get(opts, :config, ctx.config),
      now_ms: now
    )
  end

  defp said(result), do: Outcome.render(result.outcome, result.plan, result.choices)

  defp drain_requests do
    receive do
      {:double_request, _action, _request} -> drain_requests()
    after
      0 -> :ok
    end
  end

  # The task's own requests. The human-idle probe the session sends before a
  # write is the session's courtesy, not the task's, so it is left out here.
  defp requests do
    receive do
      {:double_request, "idle_ms", _request} -> requests()
      {:double_request, action, request} -> [{action, request} | requests()]
    after
      0 -> []
    end
  end

  defp actions(requests), do: Enum.map(requests, &elem(&1, 0))

  describe "the worked example" do
    test "Open Layout, turn on Grid and show Guides", ctx do
      result = task(ctx, "Open Layout, turn on Grid and show Guides.")

      assert %Outcome{
               status: :verified,
               goals: [
                 %{index: 1, result: :changed},
                 %{index: 2, result: :already},
                 %{index: 3, result: :changed}
               ],
               last_dispatch: :sent,
               any_input: true
             } = result.outcome

      assert said(result) == "Layout is open. Grid was already on. I turned on Guides."
      assert Double.state(ctx.world, :layout)
      assert Double.state(ctx.world, :grid)
      assert Double.state(ctx.world, :guides)

      sent = requests()

      assert actions(sent) ==
               ~w(elements elements expand elements elements toggle elements)

      [{_, offer}, {_, layout}, {_, expand}, {_, grid}, {_, guides}, {_, toggle}, {_, final}] =
        sent

      refute Map.has_key?(offer, "query")
      assert layout["query"] == %{"role" => "disclosure", "name" => "Layout"}
      assert grid["query"] == %{"role" => "checkbox", "name" => "Grid"}
      assert guides["query"] == %{"role" => "checkbox", "name" => "Guides"}
      refute Map.has_key?(final, "query")

      # The transition the expand is known to make, waited on in the same
      # request: the child it opens for.
      assert %{"kind" => "semantic", "until" => %{"kind" => "appears", "name" => "Grid"}} =
               expand["check"]

      assert toggle["on"] == true
      assert toggle["target_id"] == "t-1"

      # Every request names the task's turn and carries what is left of its
      # deadline, never more than the admission deadline.
      for {_action, request} <- sent do
        assert request["fermix_turn"].session_id =~ "voice_delegation_"
        assert request["fermix_budget_ms"] in 1..@admission_ms
        refute Map.has_key?(request, "fermix_deadline")
      end

      assert result.stats.reads == 5
      assert result.stats.writes == 2
      assert result.stats.verifications == 3
      assert result.stats.refusals == 0
      assert result.stats.stops == 0
    end

    test "an already-correct request sends no input", ctx do
      result = task(ctx, "turn on Sidebar")

      assert %Outcome{status: :verified, goals: [%{index: 1, result: :already}]} =
               result.outcome

      assert result.outcome.any_input == false
      assert said(result) == "Sidebar was already on."
      refute "toggle" in actions(requests())
    end
  end

  # M119 section 11 change 6: only a semantic binding can promise zero local
  # captures, and they are counted from window discovery through release. The
  # world logs every request since the setup's bind, so the count covers the
  # bind, a fresh list of windows, the task and the scope's end.
  describe "a semantic task" do
    test "captures nothing from discovery to release, and names its binding in every request",
         ctx do
      assert {:ok, [_fixture]} = WindowPicker.list(driver: Double.driver(ctx.world))
      result = task(ctx, "Open Layout, turn on Grid and show Guides.")
      assert %Outcome{status: :verified} = result.outcome
      :ok = SessionManager.end_scope(@scope)

      sent = Double.requests(ctx.world)
      assert Double.captures(ctx.world) == 0

      for request <- sent do
        refute request["action"] in ~w(screenshot wait_for_change inspect), inspect(request)
        refute request["check"] in ["image", %{"kind" => "image"}], inspect(request)
        refute Map.has_key?(request, "region"), inspect(request)
      end

      discovery = Enum.filter(sent, &(&1["action"] in ~w(windows select_target)))
      assert Enum.map(discovery, & &1["action"]) == ~w(windows select_target windows)

      for request <- discovery do
        assert request["mode"] == "semantic"
        refute Map.has_key?(request, "display")
      end

      work = Enum.filter(sent, &(&1["action"] in ~w(elements expand toggle)))
      assert length(work) == 7
      assert Enum.all?(work, &(&1["target_id"] == "t-1"))
    end
  end

  describe "resolving a goal" do
    test "a control that vanished after its parent expanded is not found, never guessed", ctx do
      Double.set(ctx.world, :rulers, :shown, :never)

      result = task(ctx, "Open Layout and turn on Rulers")

      assert %Outcome{
               status: :partial,
               goals: [%{index: 1, result: :changed}],
               unresolved: 2,
               reason: :not_found,
               last_dispatch: :not_sent,
               any_input: true
             } = result.outcome

      assert said(result) == "Layout is open. I couldn't find Rulers."
      refute "toggle" in actions(requests())
    end

    test "a disabled control is refused before input", ctx do
      result = task(ctx, "turn on Snapping")

      assert %Outcome{status: :blocked, reason: :disabled, unresolved: 1, any_input: false} =
               result.outcome

      assert said(result) == "Snapping can't be changed right now. I didn't change anything."
      refute "toggle" in actions(requests())
    end

    test "a secure field is refused before input", ctx do
      Double.set(ctx.world, :sidebar, :secure, true)

      result = task(ctx, "turn off Sidebar")

      assert %Outcome{status: :blocked, reason: :secure_field, any_input: false} = result.outcome
      refute "toggle" in actions(requests())
    end

    test "a control whose route is not listed is refused, never pressed instead", ctx do
      Double.set(ctx.world, :sidebar, :verbs, ["press", "focus"])

      result = task(ctx, "turn off Sidebar")

      assert %Outcome{status: :blocked, reason: :unsupported_verb, any_input: false} =
               result.outcome

      refute "toggle" in actions(requests())
      refute "press" in actions(requests())
    end

    test "a control whose state was not read is refused", ctx do
      Double.set(ctx.world, :sidebar, :state, nil)

      result = task(ctx, "turn off Sidebar")
      assert %Outcome{status: :failed, reason: :state_unknown, any_input: false} = result.outcome
    end

    test "a truncated listing offers nothing and sends nothing", ctx do
      Double.update(ctx.world, &%{&1 | truncated: "nodes"})

      result = task(ctx, "turn off Sidebar")

      assert %Outcome{status: :failed, reason: :incomplete_view, any_input: false} =
               result.outcome

      assert actions(requests()) == ["elements"]
    end

    test "a truncated find after a change stops with what was done", ctx do
      Double.script(ctx.world, fn
        %{"action" => "elements", "query" => %{"name" => "Guides"}}, _n ->
          {:reply, {:ok, %{"scope" => "window", "elements" => [], "truncated" => "time"}}}

        _request, _n ->
          :default
      end)

      result = task(ctx, "Open Layout and show Guides")

      assert %Outcome{
               status: :partial,
               goals: [%{index: 1, result: :changed}],
               reason: :incomplete_view,
               unresolved: 2
             } = result.outcome
    end
  end

  describe "verifying" do
    test "a read-back that disagrees is not verified, and nothing is sent again", ctx do
      Double.script(ctx.world, fn
        %{"action" => "toggle"}, _n -> {:reply, {:ok, unchanged_sidebar()}}
        _request, _n -> :default
      end)

      result = task(ctx, "turn off Sidebar")

      assert %Outcome{
               status: :failed,
               reason: :not_verified,
               unresolved: 1,
               last_dispatch: :sent,
               any_input: true
             } = result.outcome

      assert said(result) == "I couldn't confirm that Sidebar changed."
      assert Enum.count(actions(requests()), &(&1 == "toggle")) == 1
    end

    test "a final view where an earlier goal no longer holds is partial", ctx do
      Double.set(ctx.world, :snapping, :enabled, true)
      world = ctx.world

      Double.script(world, fn
        %{"action" => "toggle", "on" => true}, _n ->
          Double.set(world, :sidebar, :state, true)
          :default

        _request, _n ->
          :default
      end)

      result = task(ctx, "turn off Sidebar and turn on Snapping")

      assert %Outcome{
               status: :partial,
               goals: [%{index: 1, result: :changed}, %{index: 2, result: :changed}],
               reason: :not_held,
               unresolved: 1
             } = result.outcome

      assert said(result) ==
               "I turned off Sidebar. I turned on Snapping. " <>
                 "When I checked again at the end, Sidebar was no longer off."
    end

    test "a dialog that opens stops the request", ctx do
      surfaces = [%{"kind" => "dialog", "native_kind" => "AXSheet", "label" => "Apply?"}]
      Double.update(ctx.world, &%{&1 | surfaces: surfaces})

      result = task(ctx, "turn off Sidebar")
      assert %Outcome{status: :partial, reason: :dialog_opened} = result.outcome
      assert actions(requests()) |> List.last() == "toggle"
    end

    test "a partial dispatch stops the request", ctx do
      Double.script(ctx.world, fn
        %{"action" => "toggle"}, _n -> {:reply, {:ok, partial_sidebar()}}
        _request, _n -> :default
      end)

      result = task(ctx, "turn off Sidebar")

      assert %Outcome{status: :failed, reason: :partial_dispatch, last_dispatch: :partial} =
               result.outcome
    end
  end

  # A semantic binding's controls that stop answering (compux
  # `ax_binding_unavailable`: the Accessibility grant withdrawn, or the app not
  # responding) end the task under a reason of its own, in Fermix's words: the
  # helper's detail names the window and reaches no reply. The same window
  # works again once they answer.
  describe "controls that stop answering" do
    test "end the task in Fermix's words, and the same window works again after", ctx do
      Double.script(ctx.world, fn
        %{"action" => "elements"} = request, 2 ->
          {:reply, Double.refusal(ctx.world, "ax_binding_unavailable", request)}

        _request, _n ->
          :default
      end)

      result = task(ctx, "turn off Sidebar")

      assert %Outcome{
               status: :failed,
               reason: :controls_unreachable,
               unresolved: 1,
               last_dispatch: :not_sent,
               any_input: false,
               words: nil
             } = result.outcome

      assert said(result) ==
               "The window's controls stopped answering, so I stopped. I didn't change anything."

      assert result.helper_code == nil
      assert Double.state(ctx.world, :sidebar)

      again = task(ctx, "turn off Sidebar")
      assert %Outcome{status: :verified} = again.outcome
      refute Double.state(ctx.world, :sidebar)
    end

    test "a verb they refuse sends nothing and ends the task the same way", ctx do
      Double.script(ctx.world, fn
        %{"action" => "toggle"} = request, _n ->
          {:reply, Double.refusal(ctx.world, "ax_binding_unavailable", request)}

        _request, _n ->
          :default
      end)

      result = task(ctx, "turn off Sidebar")

      assert %Outcome{reason: :controls_unreachable, last_dispatch: :not_sent, any_input: false} =
               result.outcome

      refute said(result) =~ "Window Control Fixture"
      assert Double.state(ctx.world, :sidebar)
    end
  end

  # A helper's refusal with no reason of its own is `helper_failed`; the trace
  # counts that bucket by the helper's code, a fixed protocol word, and the
  # reply never carries the refusal's detail, which names the window.
  describe "a refusal with no reason of its own" do
    test "names its code for the trace, never its detail", ctx do
      Double.script(ctx.world, fn
        %{"action" => "toggle"} = request, 1 ->
          {:reply, Double.refusal(ctx.world, "control_surface_unavailable", request)}

        %{"action" => "toggle"}, _n ->
          {:reply,
           {:error,
            {:action_failed,
             %{"ok" => false, "error" => "made_up_code", "receipt" => %{"dispatch" => "not_sent"}}}}}

        _request, _n ->
          :default
      end)

      result = task(ctx, "turn off Sidebar")

      assert %Outcome{status: :failed, reason: :helper_failed, words: nil} = result.outcome
      assert result.helper_code == "control_surface_unavailable"

      assert said(result) ==
               "Something went wrong controlling the window, so I stopped. I didn't change " <>
                 "anything."

      unnamed = task(ctx, "turn off Sidebar")
      assert unnamed.outcome.reason == :helper_failed
      assert unnamed.helper_code == nil
    end
  end

  describe "Stop and the fence" do
    test "Stop before the first write: nothing sent, the turn held", ctx do
      Double.script(ctx.world, fn
        %{"action" => "elements"}, 1 -> {:block, :offer}
        _request, _n -> :default
      end)

      id = "voice_delegation_201"
      :ok = SessionManager.name_turn(@scope, id)
      runner = Task.async(fn -> run(ctx, "turn off Sidebar", id, []) end)

      assert_receive {:double_blocked, :offer, driver}
      send(ctx.session, {:operator_control, :stop})
      result = Task.await(runner, @await_ms)
      send(driver, {:double_release, :offer, :default})

      assert %Outcome{status: :stopped, reason: :stopped, any_input: false} = result.outcome
      assert said(result) == "I stopped there. I didn't change anything."
      assert result.stats.stops == 1
      refute "toggle" in actions(requests())
      assert {:error, :operator_stopped} = OperatorStop.check({:computer_task, @scope}, id)
    end

    test "Stop during a native action: the barrier first, the result uncertain", ctx do
      Double.script(ctx.world, fn
        %{"action" => "toggle"}, _n -> {:block, :toggle}
        _request, _n -> :default
      end)

      id = "voice_delegation_202"
      :ok = SessionManager.name_turn(@scope, id)
      runner = Task.async(fn -> run(ctx, "turn off Sidebar", id, []) end)

      assert_receive {:double_blocked, :toggle, driver}
      assert :paused = SessionManager.stop_scope(@scope)
      assert_receive {:double_control, :pause}
      result = Task.await(runner, @await_ms)
      send(driver, {:double_release, :toggle, :default})

      assert %Outcome{
               status: :stopped,
               reason: :stopped,
               unresolved: 1,
               last_dispatch: :unknown,
               any_input: true
             } = result.outcome

      assert said(result) ==
               "I stopped there. I'm not sure whether my change to Sidebar went through."

      assert {:error, :operator_stopped} = OperatorStop.check({:computer_task, @scope}, id)
    end

    test "a revision named while the task waits for the person is refused before input", ctx do
      Double.script(ctx.world, fn
        %{"action" => "idle_ms"}, _n -> {:block, :idle}
        _request, _n -> :default
      end)

      id = "voice_delegation_203"
      :ok = SessionManager.name_turn(@scope, id)
      runner = Task.async(fn -> run(ctx, "turn off Sidebar", id, []) end)

      assert_receive {:double_blocked, :idle, driver}
      :ok = SessionManager.name_turn(@scope, "voice_delegation_204")
      send(driver, {:double_release, :idle, :default})
      result = Task.await(runner, @await_ms)

      assert %Outcome{status: :stopped, reason: :stopped, any_input: false} = result.outcome
      refute "toggle" in actions(requests())
      assert Double.state(ctx.world, :sidebar) == true
    end
  end

  # A seat another conversation holds, or a permission the session lacks, is
  # a refusal before input: not allowed, counted as a refusal, never a Stop.
  describe "the input seat and permissions" do
    test "a seat another conversation holds", ctx do
      :ok = InputOwner.acquire(self())

      result = task(ctx, "turn off Sidebar")

      assert_not_allowed(result, :input_busy)
      assert result.stats.writes == 1

      assert said(result) ==
               "Another conversation is using the mouse and keyboard, so I can't change this " <>
                 "window now. I didn't change anything."
    end

    test "a seat taken after a goal that needed no input is partial, never a Stop", ctx do
      Double.set(ctx.world, :snapping, :enabled, true)
      :ok = InputOwner.acquire(self())

      result = task(ctx, "turn on Sidebar and turn on Snapping")

      assert %Outcome{
               status: :partial,
               reason: :not_allowed,
               detail: :input_busy,
               goals: [%{index: 1, result: :already}],
               unresolved: 2,
               any_input: false
             } = result.outcome

      assert result.stats.stops == 0
      assert result.stats.refusals == 1
    end

    test "a seat whose holder cannot be established", ctx do
      :ok = Supervisor.terminate_child(CuSupervisor, InputOwner)
      start_supervised!({LostSeat, InputOwner})

      result = task(ctx, "turn off Sidebar")

      assert_not_allowed(result, :input_unavailable)

      assert said(result) ==
               "I couldn't tell who is using the mouse and keyboard, so I can't change this " <>
                 "window now. I didn't change anything."
    end

    test "input control the Mac has not granted", ctx do
      Double.script(ctx.world, fn
        %{"action" => "probe"}, _n ->
          {:reply, {:ok, %{"input_control" => false, "platform" => "macos"}}}

        _request, _n ->
          :default
      end)

      {:ok, opened} = reopen(ctx, ctx.config)
      ctx = %{ctx | session: opened.session, generation: opened.generation}

      result = task(ctx, "turn off Sidebar")

      assert_not_allowed(result, :input_control_denied)
      assert result.stats.writes == 0

      assert said(result) ==
               "Fermix doesn't have permission to control this computer, so I can't change " <>
                 "this window. I didn't change anything."
    end

    test "a scope whose session looks only", ctx do
      {:ok, opened} = reopen(ctx, %{ctx.config | access: :strict})
      ctx = %{ctx | session: opened.session, generation: opened.generation}

      result = task(ctx, "turn off Sidebar")

      assert_not_allowed(result, :look_only)
      assert result.stats.writes == 0
    end
  end

  describe "limits" do
    test "deadline exhaustion mid-plan returns the progress made and retries nothing", ctx do
      clock = ctx.clock

      Double.script(ctx.world, fn
        %{"action" => "expand"}, _n ->
          Agent.update(clock, &(&1 + @admission_ms + 1_000))
          :default

        _request, _n ->
          :default
      end)

      result = task(ctx, "Open Layout and show Guides")

      assert %Outcome{
               status: :partial,
               goals: [%{index: 1, result: :changed}],
               reason: :timeout,
               unresolved: 2,
               last_dispatch: :not_sent
             } = result.outcome

      assert said(result) == "Layout is open. That took too long, so I stopped."
      assert actions(requests()) == ~w(elements elements expand)
    end

    test "the parent's deadline wins when it comes first, and is passed down", ctx do
      result = task(ctx, "turn off Sidebar", handle: %{deadline_ms: 3_000})

      assert result.outcome.status == :verified
      [{_action, first} | _rest] = requests()
      assert first["fermix_budget_ms"] == 3_000
    end

    # The deadline is read again after the wait for the person: a write whose
    # deadline passed while it waited is not sent.
    test "a write whose deadline passed during the wait for the person is not sent", ctx do
      clock = ctx.clock

      Double.script(ctx.world, fn
        %{"action" => "idle_ms"}, _n ->
          Agent.update(clock, &(&1 + @admission_ms + 8_000))
          :default

        _request, _n ->
          :default
      end)

      result = task(ctx, "turn off Sidebar")

      assert %Outcome{
               status: :failed,
               reason: :timeout,
               unresolved: 1,
               last_dispatch: :not_sent,
               any_input: false
             } = result.outcome

      refute "toggle" in actions(requests())
      assert Double.state(ctx.world, :sidebar) == true
    end

    # The courtesy step's own requests carry what is left of the deadline, and
    # its wait for the person leaves the write its share.
    test "the wait for the person and its probe are held to the task's deadline", ctx do
      Double.script(ctx.world, &person_active/2)

      result = task(ctx, "turn off Sidebar", handle: %{deadline_ms: 2_000})

      assert result.outcome.status == :verified
      assert_received {:double_request, "idle_ms", probe}
      assert probe["fermix_budget_ms"] == 2_000
      assert_received {:double_request, "wait_for_idle", wait}
      assert wait["fermix_budget_ms"] == 2_000
      assert wait["timeout_ms"] == 2_000 - 2 * TaskDeadline.least_ms()
    end

    test "with no time left to wait for the person, nothing is waited for or sent", ctx do
      Double.script(ctx.world, &person_active/2)

      result = task(ctx, "turn off Sidebar", handle: %{deadline_ms: 900})

      assert %Outcome{status: :failed, reason: :timeout, any_input: false} = result.outcome
      refute_received {:double_request, "wait_for_idle", _}
      refute "toggle" in actions(requests())
    end

    test "budget exhaustion stops before the request it has no room for", ctx do
      id = "voice_delegation_301"
      :ok = SessionManager.name_turn(@scope, id)

      for _ <- 1..(Scope.max_requests() - 2) do
        {:executed, _r, {:ok, _}} =
          Primitive.run(ctx.session, %{"action" => "elements"}, turn(id))
      end

      drain_requests()
      result = run(ctx, "turn off Sidebar", id, [])

      assert %Outcome{status: :failed, reason: :budget_exhausted, any_input: false} =
               result.outcome

      assert said(result) ==
               "I ran out of steps for this request, so I stopped. I didn't change anything."

      assert actions(requests()) == ~w(elements elements)
    end

    test "twenty tasks in one scope, then an ordinary turn with its full budget", ctx do
      for n <- 1..20 do
        instruction = if rem(n, 2) == 1, do: "turn off Sidebar", else: "turn on Sidebar"
        assert %{outcome: %Outcome{status: :verified}} = task(ctx, instruction)
      end

      typed = typed()
      {:ok, chat} = SessionManager.ensure(ctx.config, typed, driver: Double.driver(ctx.world))
      assert Session.action_count(chat) == 0

      for _ <- 1..ctx.config.max_actions do
        assert {:executed, _r, {:ok, _}} = Primitive.run(chat, %{"action" => "elements"}, typed)
      end

      assert {:refused, :action_budget_exhausted} =
               Primitive.run(chat, %{"action" => "elements"}, typed)
    end
  end

  # A task's own budget running out at the helper is the task's limit, never
  # a wedged helper (M119 section 05, "Limits for the first trial"): the
  # barrier is asked for, the write is unknown, the turn closes, and the scope
  # stays bound for the next revision. A helper that does not answer within
  # its own timeout still resets.
  describe "a task's budget at the helper" do
    test "two lapsed writes leave the helper healthy and the scope bound", ctx do
      Double.script(ctx.world, fn
        %{"action" => "toggle"}, _n -> {:reply, {:error, {:timeout, :cu_task_budget, 1_500}}}
        _request, _n -> :default
      end)

      for _ <- 1..2 do
        result = task(ctx, "turn off Sidebar")

        assert %Outcome{
                 status: :failed,
                 reason: :timeout,
                 unresolved: 1,
                 last_dispatch: :unknown,
                 any_input: true
               } = result.outcome

        assert_received {:double_control, :pause}
        assert_received {:double_control, :resume}
        assert {:ok, %{closed: true, paused: false}} = Session.scope_status(ctx.session)
      end

      assert CaptureHealth.status() == :ok
      assert Process.alive?(ctx.session)

      assert {:ok, _chat} =
               SessionManager.ensure(ctx.config, typed(), driver: Double.driver(ctx.world))

      assert {:ok, _reopened} = reopen(ctx, ctx.config)
    end

    test "a lapsed wait for the person sends nothing and keeps the scope", ctx do
      Double.script(ctx.world, fn
        %{"action" => "idle_ms"}, _n -> {:reply, {:error, {:timeout, :cu_task_budget, 1_500}}}
        _request, _n -> :default
      end)

      result = task(ctx, "turn off Sidebar")

      assert %Outcome{
               status: :failed,
               reason: :timeout,
               last_dispatch: :not_sent,
               any_input: false
             } =
               result.outcome

      refute "toggle" in actions(requests())
      assert_received {:double_control, :pause}
      assert_received {:double_control, :resume}
      assert Process.alive?(ctx.session)
      assert CaptureHealth.status() == :ok
    end

    # Revision 1's write is at the helper when the call names revision 2;
    # the write then lapses. The lapse closes revision 1's turn, the one its
    # request was sent under, and revision 2 still acts.
    test "a lapse closes its own revision's turn, never the next one's", ctx do
      Double.script(ctx.world, fn
        %{"action" => "toggle"}, 1 -> {:block, :toggle}
        _request, _n -> :default
      end)

      first = "voice_delegation_501"
      :ok = SessionManager.name_turn(@scope, first)
      runner = Task.async(fn -> run(ctx, "turn off Sidebar", first, []) end)

      assert_receive {:double_blocked, :toggle, worker}
      second = "voice_delegation_502"
      :ok = SessionManager.name_turn(@scope, second)

      send(
        worker,
        {:double_release, :toggle, {:reply, {:error, {:timeout, :cu_task_budget, 1_500}}}}
      )

      lapsed = Task.await(runner, @await_ms)
      assert %Outcome{status: :failed, reason: :timeout, last_dispatch: :unknown} = lapsed.outcome
      assert {:ok, %{turn: ^second, closed: false}} = Session.scope_status(ctx.session)

      result = run(ctx, "turn off Sidebar", second, [])
      assert %Outcome{status: :verified} = result.outcome
      assert Double.state(ctx.world, :sidebar) == false
    end

    # The person presses Pause on the badge while a write is at the helper,
    # and the write then lapses. The helper applied the hold to its gate; the
    # badge's event reaches the session only after the write answered, so the
    # barrier after the lapse must not be lifted over it.
    test "a Pause pressed during a write that lapses is never lifted", ctx do
      world = ctx.world

      Double.script(world, fn
        %{"action" => "toggle"}, _n ->
          Double.update(world, &%{&1 | paused: true})
          event = %{"kind" => "indicator", "event" => "operator_pause"}
          send(self(), {:compux_session_event, :badge, event})
          {:reply, {:error, {:timeout, :cu_task_budget, 1_500}}}

        _request, _n ->
          :default
      end)

      result = task(ctx, "turn off Sidebar")

      assert %Outcome{status: :failed, reason: :timeout, last_dispatch: :unknown} =
               result.outcome

      assert_received {:double_control, :pause}
      refute_received {:double_control, :resume}
      assert Agent.get(world, & &1.paused)
      assert Session.paused?(ctx.session)
    end

    # The helper ends right after the write lapsed: the worker it ran in is
    # gone before the sync, so no hold can be read and the barrier stays.
    test "a worker gone after a lapse leaves the barrier and ends the session", ctx do
      Double.script(ctx.world, fn
        %{"action" => "toggle"}, _n ->
          send(self(), {:compux_sidecar_exit, :probe, 1})
          {:reply, {:error, {:timeout, :cu_task_budget, 1_500}}}

        _request, _n ->
          :default
      end)

      ref = Process.monitor(ctx.session)
      result = task(ctx, "turn off Sidebar")

      assert %Outcome{status: :failed, reason: :timeout, last_dispatch: :unknown} =
               result.outcome

      assert_receive {:DOWN, ^ref, :process, _session, {:shutdown, :control_unconfirmed}}
      refute_received {:double_control, :resume}
      assert CaptureHealth.status() == :ok
    end

    test "a barrier not confirmed after a lapse ends the session, never as a wedge", ctx do
      Double.script(ctx.world, fn
        %{"action" => "toggle"}, _n -> {:reply, {:error, {:timeout, :cu_task_budget, 1_500}}}
        _request, _n -> :default
      end)

      Double.script_control(ctx.world, fn
        :pause -> {:reply, {:error, :ack_timeout}}
        _control -> :default
      end)

      ref = Process.monitor(ctx.session)
      result = task(ctx, "turn off Sidebar")

      assert %Outcome{status: :failed, reason: :timeout, last_dispatch: :unknown} =
               result.outcome

      assert_receive {:DOWN, ^ref, :process, _session, {:shutdown, :control_unconfirmed}}
      refute_received {:double_control, :resume}
      assert CaptureHealth.status() == :ok
    end

    test "a helper that does not answer within its own timeout still resets", ctx do
      Double.script(ctx.world, fn
        %{"action" => "toggle"}, _n ->
          {:reply, {:error, {:timeout, :cu_sidecar_action, 30_000}}}

        _request, _n ->
          :default
      end)

      ref = Process.monitor(ctx.session)
      result = task(ctx, "turn off Sidebar")

      assert %Outcome{status: :failed, reason: :timeout, last_dispatch: :unknown} =
               result.outcome

      assert_receive {:DOWN, ^ref, :process, _session, {:shutdown, :sidecar_timeout}}
    end
  end

  # The helper ending under a task fails the task, never its caller (M119
  # section 05): a session that ended for a helper fault is the helper's
  # failure, not a Stop, and the turn is closed on the way out.
  describe "a helper that ends" do
    test "between two requests, the task fails and its caller lives", ctx do
      Double.script(ctx.world, fn
        %{"action" => "elements"}, 1 ->
          send(self(), {:compux_sidecar_exit, :probe, 1})
          :default

        _request, _n ->
          :default
      end)

      ref = Process.monitor(ctx.session)
      result = task(ctx, "turn off Sidebar")

      assert %Outcome{status: :failed, reason: :helper_failed, any_input: false} =
               result.outcome

      assert result.stats.stops == 0
      assert_receive {:DOWN, ^ref, :process, _session, {:sidecar_exited, 1}}
      refute "toggle" in actions(requests())
    end

    # The task's clock holds it after its first read until the session has
    # gone, so its next request finds no process at all: why the session
    # ended still decides the outcome.
    test "already gone before the next request, the task fails as the helper's fault", ctx do
      Double.script(ctx.world, fn
        %{"action" => "elements"}, 1 ->
          send(self(), {:compux_sidecar_exit, :probe, 1})
          :default

        _request, _n ->
          :default
      end)

      session = ctx.session
      ref = Process.monitor(session)
      gone = start_supervised!(%{id: :gone, start: {Agent, :start_link, [fn -> false end]}})

      now = fn ->
        if "elements" in Double.actions(ctx.world) and not Agent.get(gone, & &1) do
          assert_receive {:DOWN, ^ref, :process, ^session, {:sidecar_exited, 1}}, @await_ms
          Agent.update(gone, fn _ -> true end)
        end

        Agent.get(ctx.clock, & &1)
      end

      id = "voice_delegation_401"
      :ok = SessionManager.name_turn(@scope, id)
      result = run(ctx, "turn off Sidebar", id, now_ms: now)

      assert %Outcome{
               status: :failed,
               reason: :helper_failed,
               last_dispatch: :not_sent,
               any_input: false
             } = result.outcome

      assert actions(requests()) == ["elements"]
    end
  end

  describe "a crash" do
    # A crash inside the task, here its clock's, closes the turn on the way
    # out, and the crash goes on to the caller as it was.
    test "inside the task still closes its turn", ctx do
      reads = start_supervised!(%{id: :reads, start: {Agent, :start_link, [fn -> 0 end]}})

      now = fn ->
        if Agent.get_and_update(reads, &{&1, &1 + 1}) >= 1, do: raise("the clock broke")
        0
      end

      id = "voice_delegation_402"
      :ok = SessionManager.name_turn(@scope, id)

      assert_raise RuntimeError, "the clock broke", fn ->
        run(ctx, "turn off Sidebar", id, now_ms: now)
      end

      assert {:ok, %{turn: ^id, closed: true}} = Session.scope_status(ctx.session)
    end
  end

  describe "admission" do
    test "a window whose app has no reviewed surface is refused before anything is read", ctx do
      Double.update(ctx.world, &%{&1 | app: "InventedNotes"})
      {:ok, opened} = reopen(ctx, ctx.config)
      ctx = %{ctx | session: opened.session, generation: opened.generation}

      result = task(ctx, "turn off Sidebar")

      assert %Outcome{status: :blocked, reason: :no_surface, any_input: false} = result.outcome
      assert said(result) == "I can't control this app's window yet. I didn't change anything."
      refute "elements" in actions(requests())
    end

    # The binding's identity reaches the lookup: Apple's Finder, proved, is
    # reviewed whatever its window shows, so its window is read.
    test "a window whose process proved it Apple's Finder is read under Finder's policy", ctx do
      finder = %{"bundle_id" => "com.apple.finder", "team_id" => nil, "apple" => true}
      Double.update(ctx.world, &%{&1 | app: "Finder", identity: finder})
      {:ok, opened} = reopen(ctx, ctx.config)
      ctx = %{ctx | session: opened.session, generation: opened.generation}

      result = task(ctx, "turn off Sidebar")

      refute result.outcome.reason == :no_surface
      assert "elements" in actions(requests())
    end

    # A signed program owning a window under the fixture's name is not the
    # fixture: only a process that proved nothing goes by its name.
    test "a signed window named as the fixture is refused before anything is read", ctx do
      lookalike = %{
        "bundle_id" => "local.invented.fixture",
        "team_id" => "Q7W3E5R9T1",
        "apple" => false
      }

      Double.update(ctx.world, &%{&1 | identity: lookalike})
      {:ok, opened} = reopen(ctx, ctx.config)
      ctx = %{ctx | session: opened.session, generation: opened.generation}

      result = task(ctx, "turn off Sidebar")

      assert %Outcome{status: :blocked, reason: :no_surface, any_input: false} = result.outcome
      refute "elements" in actions(requests())
    end

    test "missing authorization ends the request before anything is read", ctx do
      strict = %{ctx.config | access: :strict}
      off = Config.normalize(enabled: false)

      cases = [
        {[config: strict], :not_allowed, :look_only},
        {[config: off], :not_allowed, :computer_use_off},
        {[context: %{access_waiting: true}], :not_allowed, :approval_pending},
        {[context: %{computer: studio()}], :not_allowed, :other_computer},
        {[context: %{source_trust: :guest}], :not_allowed, :not_owner},
        {[context: %{subagent_depth: 1}], :not_allowed, :worker},
        {[context: %{computer_use_origin: :unattended}], :not_allowed, :unattended},
        {[handle: %{generation: 2}], :target_lost, nil}
      ]

      for {opts, reason, detail} <- cases do
        result = task(ctx, "turn off Sidebar", opts)

        assert %Outcome{reason: ^reason, detail: ^detail, any_input: false} = result.outcome,
               "#{inspect(opts)}: #{inspect(result.outcome)}"

        assert actions(requests()) == [], inspect(opts)
      end
    end

    # Decision 8 is asked again at the executor's door: the call ended and
    # handed its tasks over while the scope's session was still up.
    test "a task of a call that handed its tasks over is refused before anything is read",
         ctx do
      calls = :"executor_handed_over_#{System.unique_integer([:positive])}"
      start_supervised!({HandedOverCalls, name: calls})
      :ok = HandedOverCalls.hold("live_call_91", calls)
      call = %{voice_call_id: "live_call_91", handed_over_calls: calls}

      result = task(ctx, "turn off Sidebar", context: call)

      assert %Outcome{status: :blocked, reason: :not_allowed, detail: :handed_over} =
               result.outcome

      assert result.outcome.any_input == false
      assert actions(requests()) == []
      assert Double.state(ctx.world, :sidebar) == true

      assert said(result) ==
               "The call this came from has ended, so I can't change this window anymore. " <>
                 "I didn't change anything."
    end

    # One plan per revision: the task closes its turn, so a second one under
    # it reads nothing, whatever the first one's outcome.
    test "a second task under the same turn reads nothing", ctx do
      id = "voice_delegation_401"
      assert %{outcome: %Outcome{status: :verified}} = task(ctx, "turn off Sidebar", turn: id)
      drain_requests()

      again = run(ctx, "turn on Sidebar", id, [])

      assert %Outcome{status: :stopped, reason: :stopped, any_input: false} = again.outcome
      assert actions(requests()) == []
      assert Double.state(ctx.world, :sidebar) == false
    end

    test "a turn the owner has not named, or a scope that ended, reads nothing", ctx do
      unnamed = run(ctx, "turn off Sidebar", "voice_delegation_999", [])
      assert %Outcome{status: :stopped, reason: :stopped} = unnamed.outcome

      :ok = SessionManager.end_scope(@scope)
      ended = task_after_end(ctx)
      assert %Outcome{status: :stopped, reason: :stopped} = ended.outcome
      assert actions(requests()) == []
    end
  end

  defp task_after_end(ctx), do: run(ctx, "turn off Sidebar", "voice_delegation_998", [])

  # An ordinary typed turn in a chat, beside the scope.
  defp typed do
    %{
      computer_use_origin: :interactive,
      conversation_key: {"cli", "c9", :root},
      session_id: "main-90",
      agent_name: "main"
    }
  end

  # The person is at the bound window, and goes idle once waited for.
  defp person_active(%{"action" => "idle_ms"}, _n),
    do: {:reply, {:ok, %{"idle_ms" => 0, "front_is_target" => true}}}

  defp person_active(%{"action" => "wait_for_idle"}, _n), do: {:reply, {:ok, %{"idle" => true}}}
  defp person_active(_request, _n), do: :default

  defp assert_not_allowed(result, detail) do
    assert %Outcome{
             status: :blocked,
             reason: :not_allowed,
             detail: ^detail,
             unresolved: 1,
             last_dispatch: :not_sent,
             any_input: false
           } = result.outcome

    assert result.stats.stops == 0
    assert result.stats.refusals == 1
    refute "toggle" in actions(requests())
  end

  defp reopen(ctx, config) do
    :ok = SessionManager.end_scope(@scope)

    {:ok, opened} =
      SessionManager.ensure_scope(config, turn("voice_delegation_150"),
        scope: @scope,
        owner: start_owner(),
        window_id: Double.window_id(),
        parent_session: "voice_live:61",
        driver: Double.driver(ctx.world)
      )

    drain_requests()
    {:ok, opened}
  end

  defp studio,
    do: %FermixCore.Computers.Computer{device_id: "dev-5b1e", name: "Invented Studio"}

  defp start_owner,
    do: start_supervised!(%{id: :second_owner, start: {Agent, :start_link, [fn -> nil end]}})

  defp unchanged_sidebar do
    %{
      "ok" => true,
      "receipt" => %{
        "dispatch" => "sent",
        "effect" => "not_observed",
        "input_method" => "ax",
        "state_before" => "on",
        "state_after" => "on",
        "surfaces" => []
      },
      "element_after" => %{
        "present" => true,
        "role" => "checkbox",
        "label" => "Sidebar",
        "enabled" => true,
        "checked" => true
      }
    }
  end

  defp partial_sidebar do
    %{
      "ok" => true,
      "receipt" => %{"dispatch" => "partial", "input_method" => "ax", "surfaces" => []}
    }
  end
end
