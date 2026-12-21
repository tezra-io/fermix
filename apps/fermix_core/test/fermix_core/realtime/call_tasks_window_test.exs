defmodule FermixCore.Realtime.CallTasksWindowTest do
  @moduledoc """
  A call's tasks while it controls a window (M119 steps 2 and 4, S2b): every
  task the voice hands over is a desktop task for that window, raised under
  the scope it records, its turn named on the scope's session before it is
  submitted and closed there first when it is cancelled or replaced; a task
  of a scope that ended is cancelled and never run as ordinary work; the
  voice is told once when control starts and once when it ends.

  The scope's session is real, over the window-control double: nothing
  reaches a real helper. async: false, because the computer-use tree is one
  per VM.
  """

  use ExUnit.Case, async: false

  alias FermixCore.ComputerTask.Matcher
  alias FermixCore.ComputerUse.Config
  alias FermixCore.ComputerUse.Session
  alias FermixCore.ComputerUse.SessionManager
  alias FermixCore.ComputerUse.Supervisor, as: CuSupervisor
  alias FermixCore.Memory.Repo
  alias FermixCore.Realtime.CallRecord
  alias FermixCore.Realtime.CallTasks
  alias FermixCore.Realtime.LiveTranscript
  alias FermixTestSupport.WindowControlDouble, as: Double

  @call_uuid "3b9e7c1d-5a2f-4e8b-9c6d-7f0a1b2c3d4e"

  # The bridge runs in the test process, as it runs in the call's: it tells
  # the test what it was given, and at a cancel whether the task's turn was
  # already closed on the scope's session.
  defmodule Bridge do
    @behaviour FermixCore.Realtime.VoiceBridge

    alias FermixCore.ComputerUse.Session

    @impl true
    def conversation_window(_bounds), do: {:ok, %{messages: [], gists: []}}
    @impl true
    def call_active?, do: false
    @impl true
    def chat_call(_key, _channel), do: :none
    @impl true
    def open_call(call), do: {:ok, {:handle, call.call_id}}
    @impl true
    def show(_call, _text), do: {:ok, 7}

    @impl true
    def submit(_handle, request, callbacks) do
      send(self(), {:request, request, callbacks})
      {:ok, {:task, request.delegation_id, request.revision}}
    end

    @impl true
    def cancel(_handle, task_ref) do
      send(self(), {:bridge_cancel, task_ref, turn_closed?()})
      :ok
    end

    @impl true
    def detach(_handle, task_ref, _task) do
      send(self(), {:bridge_detach, task_ref})
      {:ok, fn _event -> :ok end}
    end

    @impl true
    def close_call(_handle), do: :ok

    defp turn_closed? do
      case Process.get(:scope_session) do
        nil -> :no_session
        pid -> closed(pid)
      end
    end

    defp closed(pid) do
      {:ok, status} = Session.scope_status(pid)
      status.closed
    catch
      :exit, _reason -> :no_session
    end
  end

  setup do
    world = start_supervised!(Double.child_spec(self()))
    start_supervised!(CuSupervisor)
    previous = Application.get_env(:fermix_core, :computer_use)
    Application.put_env(:fermix_core, :computer_use, enabled: true)
    on_exit(fn -> restore(previous) end)

    {:ok, opened} =
      SessionManager.ensure_scope(
        Config.normalize(enabled: true),
        %{computer_use_origin: :voice, session_id: "voice_live:7:window_control:1"},
        scope: @call_uuid,
        parent_session: "voice_live:7",
        owner: self(),
        window_id: Double.window_id(),
        driver: Double.driver(world)
      )

    Process.put(:scope_session, opened.session)
    scope = %{scope: @call_uuid, session: opened.session}
    %{world: world, scope: scope, session: opened.session, tasks: tasks("chat")}
  end

  describe "a task raised while a window is controlled" do
    test "is a desktop task for that window: the scope's handle, its turn named, no picture",
         ctx do
      # Words before control started are not the task's.
      transcript = said(LiveTranscript.new(), "what is on my calendar", 1_000, 2_000)
      {tasks, told} = CallTasks.window_control(ctx.tasks, ctx.scope, [on_frame()], transcript)
      assert told == [{:window_control, :on}]

      tasks = CallTasks.share(tasks, :camera)
      tasks = CallTasks.put_frame(tasks, %{source: :camera, mime_type: "image/jpeg", data: "x"})
      transcript = said(transcript, " turn on Sidebar", 3_000, 4_000)
      transcript = LiveTranscript.append(transcript, :assistant, "Sure.", 4_100, 4_500)

      {:ok, _tasks, _told} =
        CallTasks.create(tasks, "t1", 4_200, transcript, voice_request: "Enable the sidebar")

      assert_received {:request, request, callbacks}
      assert request.computer_task_scope == %{scope: @call_uuid, generation: 1}
      assert request.text == "turn on Sidebar"
      assert request.frame == nil
      assert request.sharing == nil
      assert is_function(callbacks.computer_task, 1)

      assert {:ok, %{turn: turn, closed: false}} = Session.scope_status(ctx.session)
      assert turn == request.turn_session_id
    end

    test "reads only what the owner said since the task before it", ctx do
      {tasks, _told} = CallTasks.window_control(ctx.tasks, ctx.scope, [on_frame()], quiet())
      transcript = said(quiet(), "turn on Sidebar", 1_000, 2_000)
      {:ok, tasks, _told} = CallTasks.create(tasks, "t1", 2_100, transcript)
      assert_received {:request, %{text: "turn on Sidebar"}, _callbacks}

      {tasks, _told} = CallTasks.delegation_event(tasks, "t1", 1, done("Done."), transcript)
      transcript = said(transcript, "and open Layout", 3_000, 4_000)
      {:ok, _tasks, _told} = CallTasks.create(tasks, "t2", 4_100, transcript)
      assert_received {:request, %{delegation_id: "t2", text: "and open Layout"}, _callbacks}
    end

    # A question the voice already answered is not part of the request that
    # follows it: the instruction starts after the voice last spoke.
    test "reads only what the owner said after the voice last spoke", ctx do
      {tasks, _told} = CallTasks.window_control(ctx.tasks, ctx.scope, [on_frame()], quiet())

      transcript =
        quiet()
        |> said("what time is it", 5_000, 6_000)
        |> LiveTranscript.append(:assistant, "It is ten past nine.", 6_200, 7_500)
        |> said(" turn off Sidebar", 9_000, 10_000)

      {:ok, tasks, _told} = CallTasks.create(tasks, "t1", 10_100, transcript)
      assert_received {:request, %{revision: 1, text: "turn off Sidebar"}, _callbacks}

      # A revision reads the same way: after its own task went out, and after
      # the voice's answer to what the owner asked in between.
      transcript =
        transcript
        |> said(" is it raining", 10_500, 11_000)
        |> LiveTranscript.append(:assistant, "No, it's dry.", 11_200, 12_000)
        |> said(" turn off Grid", 13_000, 14_000)

      {:ok, _tasks, _told} = CallTasks.revise(tasks, "t1", 14_100, transcript, [])
      assert_received {:request, %{revision: 2, text: "turn off Grid"}, _callbacks}
    end

    # The owner talks over a reply: one more of its deltas begins inside their
    # words. It splits nothing, so the negation reaches the matcher, which
    # stops before any change.
    test "a reply delta the owner talked over keeps their whole instruction", ctx do
      {tasks, _told} = CallTasks.window_control(ctx.tasks, ctx.scope, [on_frame()], quiet())

      transcript =
        quiet()
        |> LiveTranscript.append(:assistant, "The ferry leaves at", 6_000, 8_000)
        |> LiveTranscript.append(:assistant, " half", 8_000, 9_100)
        |> said("don't", 9_000, 9_300)
        |> LiveTranscript.append(:assistant, " past", 9_100, 9_500)
        |> said(" turn off Sidebar", 9_350, 10_200)

      {:ok, _tasks, _told} = CallTasks.create(tasks, "t1", 10_300, transcript)
      assert_received {:request, %{text: text}, _callbacks}
      assert text == "don't turn off Sidebar"
      assert Matcher.stop_before_planning(text, [], []) == {:stop, :ambiguous, :negation, []}
    end

    test "with no word of the owner's since control started, waits once, then asks", ctx do
      transcript = said(quiet(), "turn on Sidebar", 1_000, 2_000)
      {tasks, _told} = CallTasks.window_control(ctx.tasks, ctx.scope, [on_frame()], transcript)

      {:ok, tasks, []} = CallTasks.create(tasks, "t1", 2_500, transcript)
      refute_received {:request, _request, _callbacks}

      {_tasks, told} = CallTasks.context_wait_expired(tasks, "t1", 1, transcript)
      assert [{:clarify, %{id: "t1"}} | _frames] = told
      refute_received {:request, _request, _callbacks}
    end

    test "an ordinary task, with no window controlled, is as it was", ctx do
      transcript = said(quiet(), "what is on my calendar", 1_000, 2_000)
      {:ok, _tasks, _told} = CallTasks.create(ctx.tasks, "t1", 2_100, transcript)

      assert_received {:request, request, _callbacks}
      assert request.computer_task_scope == nil
      assert request.text == "user: what is on my calendar"
      assert {:ok, %{turn: "voice_live:7:window_control:1"}} = Session.scope_status(ctx.session)
    end
  end

  describe "the end of control" do
    # The scope's session is ending or gone once control ends: its end
    # revokes the turns, and the call never calls into it (M119 design 06,
    # "Race to close"), so the running task's turn is left open there.
    test "cancels the running and the waiting task, never closing a turn on the session", ctx do
      {tasks, _told} = CallTasks.window_control(ctx.tasks, ctx.scope, [on_frame()], quiet())
      transcript = said(quiet(), "turn on Sidebar", 1_000, 2_000)
      {:ok, tasks, _told} = CallTasks.create(tasks, "t1", 2_100, transcript)
      {:ok, tasks, _told} = CallTasks.create(tasks, "t2", 2_200, transcript)
      assert CallTasks.busy?(tasks)

      # The owner ends control: the window is let go at once, its release
      # answered later.
      {tasks, told} = CallTasks.window_control(tasks, nil, [], transcript)
      assert_received {:bridge_cancel, {:task, "t1", 1}, false}
      refute CallTasks.busy?(tasks)

      assert [{:cancelled, %{id: "t1"}}, {:cancelled, %{id: "t2"}} | frames] = told
      assert Enum.all?(frames, &match?({:frame, %{status: "cancelled"}}, &1))

      {_tasks, told} = CallTasks.window_control(tasks, nil, [off_frame("ended")], transcript)
      assert told == [{:window_control, {:off, :ended}}]
    end

    test "a task of the scope that ended is never run as ordinary work", ctx do
      {tasks, _told} = CallTasks.window_control(ctx.tasks, ctx.scope, [on_frame()], quiet())
      {:ok, tasks, []} = CallTasks.create(tasks, "t1", 2_500, quiet())

      {tasks, _told} = CallTasks.window_control(tasks, nil, [off_frame("stopped")], quiet())
      heard = said(quiet(), "turn on Sidebar", 2_000, 2_600)
      assert {_tasks, []} = CallTasks.context_wait_expired(tasks, "t1", 1, heard)
      refute_received {:request, _request, _callbacks}
    end

    test "Computer Use turned off ends control with its reason", ctx do
      {tasks, _told} = CallTasks.window_control(ctx.tasks, ctx.scope, [on_frame()], quiet())
      transcript = said(quiet(), "turn on Sidebar", 1_000, 2_000)
      {:ok, tasks, _told} = CallTasks.create(tasks, "t1", 2_100, transcript)

      {_tasks, told} =
        CallTasks.window_control(tasks, nil, [off_frame("computer_use_off")], transcript)

      assert [{:cancelled, %{id: "t1"}}, {:window_control, {:off, :computer_use_off}} | _] = told
    end

    test "the call's end cancels a window task, and hands none over", ctx do
      {tasks, _told} = CallTasks.window_control(ctx.tasks, ctx.scope, [on_frame()], quiet())
      transcript = said(quiet(), "turn on Sidebar", 1_000, 2_000)
      {:ok, tasks, _told} = CallTasks.create(tasks, "t1", 2_100, transcript)

      {tasks, told} = CallTasks.leave(tasks, transcript)
      assert_received {:bridge_cancel, {:task, "t1", 1}, false}
      refute_received {:bridge_detach, _ref}
      refute :handed_over in told
      assert [%{"task_id" => "t1", "state" => "cancelled"} | _] = CallTasks.recorded_tasks(tasks)
    end

    test "a window that went away under a task is told after the task's own sentence", ctx do
      {tasks, _told} = CallTasks.window_control(ctx.tasks, ctx.scope, [on_frame()], quiet())
      transcript = said(quiet(), "turn on Sidebar", 1_000, 2_000)
      {:ok, tasks, _told} = CallTasks.create(tasks, "t1", 2_100, transcript)
      {:ok, tasks, _told} = CallTasks.create(tasks, "t2", 2_200, transcript)

      lost = {:computer_task, %{status: :stopped, reason: :target_lost}}
      {tasks, []} = CallTasks.delegation_event(tasks, "t1", 1, lost, transcript)

      {tasks, told} =
        CallTasks.delegation_event(tasks, "t1", 1, done("The window went away."), transcript)

      assert [
               {:completed, %{id: "t1"}, "The window went away."},
               {:cancelled, %{id: "t2"}},
               :window_lost | _frames
             ] = told

      refute CallTasks.busy?(tasks)
      refute_received {:request, %{delegation_id: "t2"}, _callbacks}
    end
  end

  # Control stays on the same window: the turn is closed on its session
  # first, so nothing more under it is sent before the cancel lands.
  test "a cancelled task's turn is closed before its cancel while control stays on", ctx do
    {tasks, _told} = CallTasks.window_control(ctx.tasks, ctx.scope, [on_frame()], quiet())
    transcript = said(quiet(), "turn on Sidebar", 1_000, 2_000)
    {:ok, tasks, _told} = CallTasks.create(tasks, "t1", 2_100, transcript)
    assert_received {:request, %{turn_session_id: turn}, _callbacks}

    {:ok, _tasks, _told} = CallTasks.cancel(tasks, "t1", transcript)
    assert_received {:bridge_cancel, {:task, "t1", 1}, true}
    assert {:ok, %{turn: ^turn, closed: true}} = Session.scope_status(ctx.session)
  end

  test "a replaced revision's turn is closed before its cancel, and the new one named", ctx do
    {tasks, _told} = CallTasks.window_control(ctx.tasks, ctx.scope, [on_frame()], quiet())
    transcript = said(quiet(), "turn on Sidebar", 1_000, 2_000)
    {:ok, tasks, _told} = CallTasks.create(tasks, "t1", 2_100, transcript, voice_request: "a")
    assert_received {:request, %{revision: 1, turn_session_id: first}, _callbacks}

    transcript = said(transcript, " no, turn off Sidebar", 2_200, 3_000)
    {:ok, _tasks, _told} = CallTasks.revise(tasks, "t1", 3_100, transcript, voice_request: "b")

    assert_received {:bridge_cancel, {:task, "t1", 1}, true}
    assert_received {:request, %{revision: 2, turn_session_id: second} = request, _callbacks}
    assert request.text == "no, turn off Sidebar"
    assert first != second
    assert {:ok, %{turn: ^second, closed: false}} = Session.scope_status(ctx.session)
  end

  test "the voice is told once as control starts, and once as it ends", ctx do
    {tasks, told} = CallTasks.window_control(ctx.tasks, ctx.scope, [on_frame()], quiet())
    assert told == [{:window_control, :on}]

    # The same window picked again, and a refused swap, say nothing.
    {tasks, []} = CallTasks.window_control(tasks, ctx.scope, [on_frame()], quiet())
    refused = Map.put(on_frame(), :reason, "busy")
    {tasks, []} = CallTasks.window_control(tasks, ctx.scope, [refused], quiet())

    {tasks, told} = CallTasks.window_control(tasks, nil, [off_frame("stopped")], quiet())
    assert told == [{:window_control, {:off, :stopped}}]

    # Off with nothing on says nothing.
    assert {_tasks, []} = CallTasks.window_control(tasks, nil, [off_frame("ended")], quiet())
  end

  defp tasks(conversation) do
    {:ok, tasks} =
      [
        call_id: "voice_live:7",
        call_uuid: @call_uuid,
        conversation: conversation,
        device_id: "device-1",
        voice_provider: :openai,
        meta: %{session_id: "voice_live:7", engine: "openai_live", provider: "openai"},
        clock: fn -> 10_000 end,
        record_opts: CallRecord.repo_opts(Repo)
      ]
      |> CallTasks.new()
      |> CallTasks.put_bridge(Bridge)
      |> CallTasks.open_record("openai_live", ~U[2026-11-02 09:00:00Z])
      |> CallTasks.open_bridge_call()

    tasks
  end

  defp quiet, do: LiveTranscript.new()

  defp said(transcript, text, start_ms, end_ms),
    do: LiveTranscript.append(transcript, :user, text, start_ms, end_ms)

  defp done(text), do: {:result, {:ok, text}}

  defp on_frame,
    do: %{
      type: "window_control",
      on: true,
      target: %{app: "WindowControlFixture", title: "Window Control Fixture"}
    }

  defp off_frame(reason), do: %{type: "window_control", on: false, reason: reason}

  defp restore(nil), do: Application.delete_env(:fermix_core, :computer_use)
  defp restore(value), do: Application.put_env(:fermix_core, :computer_use, value)
end
