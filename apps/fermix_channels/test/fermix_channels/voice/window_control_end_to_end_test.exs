defmodule FermixChannels.Voice.WindowControlEndToEndTest do
  @moduledoc """
  A task a voice call hands over while it controls a window, end to end on
  both task engines (M119 S2b):

      fake GPT-Live or Grok wire
        ↕ LiveSessionServer / GrokSessionServer   (window control on)
        ↕ FermixChannels.Voice.Bridge             (the real bridge)
        ↕ Gateway.ingest → Gateway.Queue → TurnRunner (the real runner)
        ↕ Tools.ComputerTask on the scope's own session
        ↕ FermixChannels.Channels.Voice           (the real adapter)
        ↕ back to the call as the checked sentence

  The provider is a double that tells the test whenever it is reached, so
  the window task's whole interval, its reply included, is shown to make no
  model call, while an ordinary task after control ends does make one.

  Hermetic: no network (fake voice wires), no real provider, no keychain, no
  real FERMIX_HOME, and no real screen: the helper is the window-control
  double, driven through this machine's computer-use tree started per test.
  Each call is private, so its rows land in the call's own store. The globals
  it touches, the `:voice_bridge`, `:realtime` and `:computer_use` app env,
  are established and restored here.
  """

  use ExUnit.Case, async: false

  alias FermixChannels.Gateway.Queue
  alias FermixChannels.Voice.Bridge
  alias FermixCore.Agents.ConversationKey
  alias FermixCore.Agents.RuntimeContext
  alias FermixCore.Agents.TurnRunner
  alias FermixCore.Agents.VoiceCall
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.ComputerUse.Config, as: CuConfig
  alias FermixCore.ComputerUse.Supervisor, as: CuSupervisor
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Realtime.CallLease
  alias FermixCore.Realtime.CallRegistry
  alias FermixCore.Realtime.Config
  alias FermixCore.Realtime.GrokSessionServer
  alias FermixCore.Realtime.LiveSessionServer
  alias FermixCore.Realtime.SessionControl
  alias FermixCore.Realtime.XAIRealtimeClient
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.WindowControlDouble, as: Double

  @moduletag :capture_log

  # A turn's steps, a call's end and a bind run in other processes.
  @arrival_ms 10_000
  @call_registry Module.concat(__MODULE__, CallRegistry)
  @call_lease Module.concat(__MODULE__, CallLease)
  @turned_off "I turned off Sidebar."
  @turned_on "I turned on Sidebar."
  @gone "The window went away, so I stopped. I didn't change anything."
  @ordinary_answer "Your calendar is clear today."

  defmodule FakeLiveClient do
    @name __MODULE__.State

    def start_agent(test_pid),
      do: Agent.start_link(fn -> %{test_pid: test_pid, events: []} end, name: @name)

    def start_link(opts) do
      Agent.update(@name, &Map.put(&1, :parent, Keyword.fetch!(opts, :parent)))
      {:ok, Process.whereis(@name)}
    end

    def send_event(_pid, %{type: "session.close"} = event) do
      record(event)
      parent = Agent.get(@name, & &1.parent)
      send(parent, {:openai_live_event, {:session_closed, "close_requested", 12.0}})
      :ok
    end

    def send_event(_pid, event), do: record(event)

    def close(_pid), do: :ok
    def events, do: Agent.get(@name, & &1.events)

    defp record(event), do: Agent.update(@name, &%{&1 | events: &1.events ++ [event]})
  end

  defmodule FakeXAI do
    @name __MODULE__.State

    def start_agent(test_pid),
      do: Agent.start_link(fn -> %{test_pid: test_pid, events: [], socket: nil} end, name: @name)

    def start_link(opts) do
      parent = Keyword.fetch!(opts, :parent)
      {:ok, socket} = Agent.start_link(fn -> parent end)
      Agent.update(@name, &%{&1 | socket: socket})
      {:ok, socket}
    end

    def send_event(_pid, event), do: Agent.update(@name, &%{&1 | events: &1.events ++ [event]})
    def close(socket), do: Agent.stop(socket)
    def events, do: Agent.get(@name, & &1.events)

    def deliver(frame) do
      socket = Agent.get(@name, & &1.socket)
      {:ok, decoded} = XAIRealtimeClient.decode_server_event(frame)
      send(Agent.get(socket, & &1), {:xai_realtime_event, socket, decoded})
      :ok
    end
  end

  # The real bridge, pointed at this test's queue (as `LiveEndToEndTest`'s).
  defmodule QueueBoundBridge do
    @behaviour FermixCore.Realtime.VoiceBridge

    @name __MODULE__.State

    def bind(queue), do: Agent.start(fn -> queue end, name: @name)

    def unbind do
      case Process.whereis(@name) do
        nil -> :ok
        pid -> Agent.stop(pid)
      end
    end

    @impl true
    def conversation_window(bounds), do: Bridge.conversation_window(bounds)
    @impl true
    def call_active?, do: Bridge.call_active?()
    @impl true
    def chat_call(key, channel), do: Bridge.chat_call(key, channel)
    @impl true
    def show(call, text), do: Bridge.show(call, text)

    @impl true
    def open_call(call),
      do: Bridge.open_call(Map.put(call, :agent_server, Agent.get(@name, & &1)))

    @impl true
    def submit(handle, request, callbacks), do: Bridge.submit(handle, request, callbacks)
    @impl true
    def cancel(handle, task_ref), do: Bridge.cancel(handle, task_ref)
    @impl true
    def detach(handle, task_ref, task), do: Bridge.detach(handle, task_ref, task)
    @impl true
    def close_call(handle), do: Bridge.close_call(handle)
  end

  # The primary provider: it answers an ordinary turn and tells the test.
  defmodule TouchAdapter do
    @behaviour FermixCore.Providers.Adapter

    @impl true
    def chat(_messages, _capabilities, opts) do
      send(Keyword.fetch!(opts, :test_pid), :model_called)

      {:ok,
       %{
         content: "Your calendar is clear today.",
         tool_calls: [],
         provider_state: %{},
         usage: %{prompt_tokens: 10, completion_tokens: 2, total_tokens: 12},
         model: "mock-model"
       }}
    end

    @impl true
    def continue(_provider_state, _results, _opts), do: {:error, :unexpected_continue}
    @impl true
    def to_provider_tools(capabilities), do: capabilities
    @impl true
    def parse_tool_calls(_response), do: []
    @impl true
    def parse_response(response), do: response
    @impl true
    def supports_streaming?, do: false
  end

  # Checks a turn out as `MainAgent` does for a hand-off (the call's own
  # store, no review), and tells the test what that conversation held as the
  # turn began: the turns before it, commits included, have all finished.
  defmodule StubMainAgent do
    use GenServer

    def start_link(turn_state), do: GenServer.start_link(__MODULE__, turn_state)

    @impl true
    def init(turn_state), do: {:ok, turn_state}

    @impl true
    def handle_call({:checkout_turn_state, msg}, _from, turn_state) do
      {:ok, voice_call} = VoiceCall.from_message(msg)
      store = voice_call.conversation_store
      held = ConversationStore.get_history(ConversationKey.from(msg), server: store)
      send(turn_state.test_pid, {:checkout, msg, Enum.map(held, &{&1.role, &1.content})})

      {:reply, {:ok, %{turn_state | conversation_store: store, memory_review?: false}, :hit},
       turn_state}
    end
  end

  setup do
    previous = %{
      voice_bridge: Application.get_env(:fermix_core, :voice_bridge),
      realtime: Application.get_env(:fermix_core, :realtime),
      computer_use: Application.get_env(:fermix_core, :computer_use)
    }

    Application.put_env(:fermix_core, :voice_bridge, QueueBoundBridge)
    Application.put_env(:fermix_core, :computer_use, enabled: true)
    on_exit(fn -> Enum.each(previous, fn {key, value} -> restore(key, value) end) end)

    world = start_supervised!(Double.child_spec(self()))
    start_supervised!(CuSupervisor)
    registry = :"window_e2e_reg_#{System.unique_integer([:positive])}"
    start_supervised!({CapabilityRegistry, name: registry}, id: registry)
    turns = start_supervised!({Task.Supervisor, []})
    agent = start_supervised!({StubMainAgent, turn_state(registry, turns)})

    queue =
      start_supervised!(
        {Queue,
         name: :"window_e2e_queue_#{System.unique_integer([:positive])}",
         main_agent: agent,
         turn_runner: TurnRunner,
         task_supervisor: turns},
        id: :window_e2e_queue
      )

    {:ok, _binding} = QueueBoundBridge.bind(queue)
    on_exit(&QueueBoundBridge.unbind/0)
    start_supervised!(%{id: :fake_live, start: {FakeLiveClient, :start_agent, [self()]}})
    start_supervised!(%{id: :fake_xai, start: {FakeXAI, :start_agent, [self()]}})
    start_supervised!({CallLease, name: @call_lease})
    start_supervised!({CallRegistry, name: @call_registry})

    deps = [
      computer_use: fn -> CuConfig.normalize(enabled: true) end,
      binding: fn ->
        %{targets?: true, target_modes: ["semantic", "visual"], indicator: :present}
      end,
      macos?: true,
      driver: Double.driver(world)
    ]

    %{world: world, window_opts: [window_control: true, window_control_deps: deps]}
  end

  test "GPT Live: window tasks run with no model call, and an ordinary one after", ctx do
    Process.flag(:trap_exit, true)
    Application.put_env(:fermix_core, :realtime, Config.to_keyword(live_config()))
    session = start_live(ctx.window_opts)
    :ok = SessionControl.call_start(session)

    send(
      session,
      {:openai_live_event, {:session_started, %{id: "sess_w", expires_at: 1_000_000}}}
    )

    assert_receive {:realtime, %{type: "call_ready", call_id: call_id}}, @arrival_ms
    watch(call_id)
    control_window(session)

    say_live(session, "turn off Sidebar", 5_000, 6_000)
    send(session, {:openai_live_event, {:delegation_created, "dg_1", 6_200}})
    assert_task_answered("dg_1", @turned_off)
    assert spoken_live?("dg_1", @turned_off)
    refute Double.state(ctx.world, :sidebar)

    say_live(session, "turn on Sidebar", 7_000, 8_000)
    send(session, {:openai_live_event, {:delegation_created, "dg_2", 8_200}})
    held = assert_task_answered("dg_2", @turned_on)
    assert held == [{"user", "turn off Sidebar"}, {"assistant", @turned_off}]
    assert Double.state(ctx.world, :sidebar)
    assert_window_interval_quiet()

    :ok = SessionControl.window_control(session, :off)
    assert_receive {:realtime, %{type: "window_control", on: false, reason: "ended"}}, @arrival_ms

    say_live(session, "what is on my calendar", 9_000, 10_000)
    send(session, {:openai_live_event, {:delegation_created, "dg_3", 10_200}})
    assert_ordinary_after_control("dg_3")
    hang_up(session)
  end

  # The helper refuses the window as gone (`target_unavailable`) under a
  # task: the executor's own outcome, through the real runner, queue, bridge
  # and adapter, ends control `window_closed` after the task's sentence.
  test "GPT Live: a window gone under a task ends control after its sentence", ctx do
    Process.flag(:trap_exit, true)
    Application.put_env(:fermix_core, :realtime, Config.to_keyword(live_config()))
    session = start_live(ctx.window_opts)
    :ok = SessionControl.call_start(session)

    send(
      session,
      {:openai_live_event, {:session_started, %{id: "sess_w", expires_at: 1_000_000}}}
    )

    assert_receive {:realtime, %{type: "call_ready"}}, @arrival_ms
    control_window(session)
    gone = {:error, {:action_failed, %{"ok" => false, "error" => "target_unavailable"}}}

    Double.script(ctx.world, fn
      %{"action" => "elements"}, _count -> {:reply, gone}
      _request, _count -> :default
    end)

    say_live(session, "turn off Sidebar", 5_000, 6_000)
    send(session, {:openai_live_event, {:delegation_created, "dg_1", 6_200}})
    assert_receive {:checkout, _msg, _held}, @arrival_ms

    assert_receive {:realtime,
                    %{type: "task", delegation_id: "dg_1", status: "completed", summary: @gone}},
                   @arrival_ms

    assert_receive {:realtime, %{type: "window_control", on: false, reason: "window_closed"}},
                   @arrival_ms

    assert spoken_live?("dg_1", @gone)
    assert Double.state(ctx.world, :sidebar)
    refute_received :model_called
    hang_up(session)
  end

  test "Grok: window tasks run with no model call, and an ordinary one after", ctx do
    Process.flag(:trap_exit, true)
    {session, clock} = start_grok(ctx.window_opts)
    :ok = SessionControl.call_start(session)
    configure_grok(session)
    assert_receive {:realtime, %{type: "call_ready", call_id: call_id}}, @arrival_ms
    greet_grok(session)
    watch(call_id)
    control_window(session)

    say_grok(clock, session, "u1", "turn off Sidebar", 5_000)
    call_grok(session, "call_1", "Hide the sidebar")

    assert_receive {:realtime, %{type: "task", delegation_id: id_1, status: "running"}},
                   @arrival_ms

    assert_task_answered(id_1, @turned_off)
    assert grok_output?("call_1", @turned_off)
    refute Double.state(ctx.world, :sidebar)

    say_grok(clock, session, "u2", "turn on Sidebar", 7_000)
    call_grok(session, "call_2", "Show the sidebar")

    assert_receive {:realtime, %{type: "task", delegation_id: id_2, status: "running"}},
                   @arrival_ms

    held = assert_task_answered(id_2, @turned_on)
    assert held == [{"user", "turn off Sidebar"}, {"assistant", @turned_off}]
    assert Double.state(ctx.world, :sidebar)
    assert_window_interval_quiet()

    :ok = SessionControl.window_control(session, :off)
    assert_receive {:realtime, %{type: "window_control", on: false, reason: "ended"}}, @arrival_ms

    say_grok(clock, session, "u3", "what is on my calendar", 9_000)
    call_grok(session, "call_3", "Check the calendar")

    assert_receive {:realtime, %{type: "task", delegation_id: id_3, status: "running"}},
                   @arrival_ms

    assert_ordinary_after_control(id_3)
    hang_up(session)
  end

  ## The checks both engines share

  defp watch(call_id) do
    TelemetryCapture.attach(
      [[:fermix, :tool, :exec], [:fermix, :provider, :call]],
      parent_session: call_id
    )
  end

  # What the call's conversation held as the task's turn began.
  defp assert_task_answered(id, sentence) do
    assert_receive {:checkout, msg, held}, @arrival_ms
    assert {:ok, %{computer_task_scope: %{generation: 1}}} = VoiceCall.from_message(msg)

    assert_receive {:realtime,
                    %{type: "task", delegation_id: ^id, status: "completed", summary: ^sentence}},
                   @arrival_ms

    # The one engine-dispatched exec of the one invocation, under the call.
    assert_receive {:telemetry, [:fermix, :tool, :exec], _, %{tool: "computer_task"} = exec},
                   @arrival_ms

    assert exec.dispatched_by == "engine"
    assert exec.success == true
    held
  end

  # From the first window task's checkout to the last one's spoken answer:
  # no model call, no provider event and no other tool event.
  defp assert_window_interval_quiet do
    refute_received :model_called
    refute_received {:telemetry, [:fermix, :provider, :call], _, _}
    refute_received {:telemetry, [:fermix, :tool, :exec], _, _}
  end

  defp assert_ordinary_after_control(id) do
    assert_receive {:checkout, msg, held}, @arrival_ms
    assert {:ok, voice_call} = VoiceCall.from_message(msg)
    assert Map.get(voice_call, :computer_task_scope) == nil
    assert length(held) == 4
    assert_receive :model_called, @arrival_ms

    assert_receive {:realtime,
                    %{
                      type: "task",
                      delegation_id: ^id,
                      status: "completed",
                      summary: @ordinary_answer
                    }},
                   @arrival_ms
  end

  defp control_window(session) do
    :ok = SessionControl.window_control(session, :list)
    assert_receive {:realtime, %{type: "window_list", windows: [%{id: window_id}]}}, @arrival_ms
    :ok = SessionControl.window_control(session, {:on, window_id})
    assert_receive {:realtime, %{type: "window_control", on: true}}, @arrival_ms
  end

  defp hang_up(session) do
    :ok = SessionControl.call_stop(session)
    assert_receive {:EXIT, ^session, {:shutdown, :call_stop}}, @arrival_ms
  end

  ## GPT Live

  defp start_live(extra) do
    opts =
      [
        companion: self(),
        endpoint: :desktop,
        call_lease: @call_lease,
        config: live_config(),
        api_key: "sk-test",
        device_id: "device-1",
        session_scope: "voice_live:#{System.unique_integer([:positive, :monotonic])}",
        live_client: FakeLiveClient,
        voice_bridge: QueueBoundBridge,
        call_registry: @call_registry,
        prompt: "# LIVE.md",
        clock: fn -> 0 end,
        unix_clock: fn -> 1_000 end,
        usage_tick_ms: 60_000
      ] ++ extra

    {:ok, session} = LiveSessionServer.start_link(opts)
    on_exit(fn -> await_down(session) end)
    session
  end

  defp live_config do
    Config.normalize(
      enabled: true,
      engine: "openai_live",
      model: "gpt-live-1",
      voice: "marin",
      max_session_minutes: 15,
      max_estimated_cost_cents_per_session: 100,
      persist_transcripts: false,
      conversation: "private"
    )
  end

  defp say_live(session, text, start_ms, end_ms) do
    send(session, {:openai_live_event, {:transcript_delta, :user, text, start_ms, end_ms}})
    :sys.get_state(session)
  end

  defp spoken_live?(id, sentence) do
    Enum.any?(FakeLiveClient.events(), fn event ->
      event.type == "session.commentary.append" and event.delegation_id == id and
        event.content == sentence
    end)
  end

  ## Grok

  defp start_grok(extra) do
    clock = start_supervised!({Agent, fn -> 0 end}, id: :grok_clock)

    opts =
      [
        companion: self(),
        endpoint: :desktop,
        call_lease: @call_lease,
        config: grok_config(),
        api_key: "xai-test",
        device_id: "device-1",
        session_scope: "voice_live:#{System.unique_integer([:positive, :monotonic])}",
        client: FakeXAI,
        voice_bridge: QueueBoundBridge,
        call_registry: @call_registry,
        prompt: "## Role & Persona\nYou are Fermix.",
        unix_clock: fn -> 1_000 end,
        gist: [],
        clock: fn -> Agent.get(clock, & &1) end
      ] ++ extra

    {:ok, session} = GrokSessionServer.start_link(opts)
    on_exit(fn -> await_down(session) end)
    {session, clock}
  end

  defp grok_config do
    Config.normalize(
      enabled: true,
      engine: "xai_realtime",
      model: "grok-voice-3.0",
      voice: "eve",
      max_session_minutes: 15,
      max_estimated_cost_cents_per_session: 100,
      conversation: "private"
    )
  end

  defp configure_grok(session) do
    FakeXAI.deliver(%{"type" => "session.created", "session" => %{"id" => "sess_g"}})

    FakeXAI.deliver(%{
      "type" => "session.updated",
      "session" => %{"turn_detection" => %{"type" => "server_vad"}}
    })

    :sys.get_state(session)
  end

  # The greeting's reply starts and ends, so later replies are not held.
  defp greet_grok(session) do
    [%{response: %{metadata: metadata}} | _] =
      Enum.filter(FakeXAI.events(), &(&1.type == "response.create"))

    FakeXAI.deliver(%{
      "type" => "response.created",
      "response" => %{"id" => "r_hi", "metadata" => metadata}
    })

    FakeXAI.deliver(%{
      "type" => "response.done",
      "response" => %{"id" => "r_hi", "status" => "completed"}
    })

    :sys.get_state(session)
  end

  defp say_grok(clock, session, item_id, text, at_ms) do
    Agent.update(clock, fn _ms -> at_ms end)
    FakeXAI.deliver(%{"type" => "input_audio_buffer.speech_started", "item_id" => item_id})
    :sys.get_state(session)
    Agent.update(clock, fn _ms -> at_ms + 1_000 end)
    FakeXAI.deliver(%{"type" => "input_audio_buffer.speech_stopped", "item_id" => item_id})

    FakeXAI.deliver(%{
      "type" => "conversation.item.input_audio_transcription.completed",
      "item_id" => item_id,
      "transcript" => text
    })

    :sys.get_state(session)
  end

  defp call_grok(session, call_id, request) do
    FakeXAI.deliver(%{
      "type" => "response.function_call_arguments.done",
      "response_id" => "r_" <> call_id,
      "item_id" => "fc_" <> call_id,
      "call_id" => call_id,
      "name" => "fermix_task",
      "arguments" => Jason.encode!(%{action: "submit", request: request})
    })

    :sys.get_state(session)
  end

  defp grok_output?(call_id, sentence) do
    Enum.any?(FakeXAI.events(), fn
      %{type: "conversation.item.create", item: %{type: "function_call_output"} = item} ->
        item.call_id == call_id and Jason.decode!(item.output)["result"] == sentence

      _event ->
        false
    end)
  end

  ## The turn's world

  defp turn_state(registry, turns) do
    %{
      test_pid: self(),
      adapter: TouchAdapter,
      adapter_opts: [model: "mock-model", test_pid: self()],
      provider: nil,
      adapter_overrides: [],
      capability_registry: registry,
      conversation_store: nil,
      runtime_context: runtime_context(),
      memory_agent_id: "main",
      memory_owner_id: "default",
      memory_review?: false,
      skill_registry: nil,
      agent_supervisor: nil,
      task_supervisor: turns,
      journal_base_dir: nil,
      memory_store: nil,
      memory_repo: nil,
      main_agent_server: nil
    }
  end

  defp runtime_context do
    profile = fn trust ->
      %{
        trust: trust,
        capabilities: [],
        runtime_message: %{role: "system", content: "runtime contract"},
        runtime_accounting: %{part: :runtime}
      }
    end

    %RuntimeContext{
      agent_id: "main",
      built_at_ms: 0,
      base_messages: [%{role: "system", content: "owner persona"}],
      stable_messages: [%{role: "system", content: "owner persona"}],
      volatile_messages: [],
      base_accounting: [],
      available_skills: [],
      operator_profile: profile.(:operator),
      guest_profile: profile.(:guest)
    }
  end

  defp await_down(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      @arrival_ms -> raise "the voice session never stopped"
    end
  end

  defp restore(key, nil), do: Application.delete_env(:fermix_core, key)
  defp restore(key, value), do: Application.put_env(:fermix_core, key, value)
end
