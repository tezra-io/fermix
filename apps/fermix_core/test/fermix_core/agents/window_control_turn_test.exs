defmodule FermixCore.Agents.WindowControlTurnTest do
  @moduledoc """
  The turn a task raised while a voice call controls a window runs as
  (M119 S2b): chosen in `TurnRunner.run/5` before anything of an ordinary
  turn is composed, it runs `computer_task` once through `Capability.execute/3`
  and answers with the checked sentence, with no model call, and its commit
  stores the instruction and the spoken result and nothing else.

  Every helper reply is the window-control double's, and the provider is a
  double that tells the test if it is ever reached. async: false, because the
  computer-use tree is one per VM.
  """

  use ExUnit.Case, async: false

  alias FermixCore.Agents.RuntimeContext
  alias FermixCore.Agents.TurnRunner
  alias FermixCore.Agents.WindowControlTurn
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.ComputerTask
  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Outcome
  alias FermixCore.ComputerTask.Plan
  alias FermixCore.ComputerTask.SurfacePolicy
  alias FermixCore.ComputerUse.Config
  alias FermixCore.ComputerUse.SessionManager
  alias FermixCore.ComputerUse.Supervisor, as: CuSupervisor
  alias FermixCore.Memory.ConversationStore
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.WindowControlDouble, as: Double

  @call_uuid "8d2e6b10-4c7a-4f3e-9a51-2b6c0e7d9f84"
  @call_id "voice_live_6315"
  @private_key {"voice", @call_uuid, :root}
  @chat_key {"companion", "main", :root}
  @asked "Open Layout, turn on Grid and show Guides."
  @answered "Layout is open. Grid was already on. I turned on Guides."

  # The primary provider: any call reaching it is a defect on this path.
  defmodule TouchAdapter do
    @behaviour FermixCore.Providers.Adapter

    @impl true
    def chat(messages, _capabilities, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:model_called, messages})

      {:ok,
       %{
         content: "Your calendar is clear.",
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

  # A conversation store that records each write and refuses every read, so
  # a test sees exactly what the turn stored and that it read no history.
  defmodule RecordingStore do
    use GenServer

    def start_link(test), do: GenServer.start_link(__MODULE__, test)

    @impl true
    def init(test), do: {:ok, test}

    @impl true
    def handle_call({:add_message, key, role, content, opts}, _from, test) do
      send(test, {:stored, key, role, content, Keyword.delete(opts, :server)})
      {:reply, :ok, test}
    end

    def handle_call(request, _from, test) do
      send(test, {:store_read, request})
      {:reply, {:conversation_load_failed, :read_on_a_window_turn}, test}
    end
  end

  setup do
    world = start_supervised!(Double.child_spec(self()))
    owner = start_supervised!(%{id: :owner, start: {Agent, :start_link, [fn -> nil end]}})
    start_supervised!(CuSupervisor)
    registry = :"window_turn_reg_#{System.unique_integer([:positive])}"
    start_supervised!({CapabilityRegistry, name: registry}, id: registry)
    store = :"window_turn_store_#{System.unique_integer([:positive])}"
    start_supervised!({ConversationStore, name: store, max_messages: 128, repo: nil}, id: store)

    previous = %{
      computer_use: Application.get_env(:fermix_core, :computer_use),
      compaction: Application.get_env(:fermix_core, :compaction)
    }

    Application.put_env(:fermix_core, :computer_use, enabled: true)
    Application.put_env(:fermix_core, :compaction, enabled: false)
    on_exit(fn -> Enum.each(previous, fn {key, value} -> restore(key, value) end) end)

    {:ok, opened} =
      SessionManager.ensure_scope(
        Config.normalize(enabled: true),
        %{computer_use_origin: :voice, session_id: "voice_live:#{@call_id}:window_control:1"},
        scope: @call_uuid,
        parent_session: @call_id,
        owner: owner,
        window_id: Double.window_id(),
        driver: Double.driver(world)
      )

    %{world: world, registry: registry, store: store, generation: opened.generation}
  end

  describe "which turn is a window task" do
    test "only a trusted voice turn that carries a scope handle", ctx do
      turn = turn_id()
      assert {:ok, voice_call} = WindowControlTurn.from_message(window_msg(ctx, @asked, turn))
      assert voice_call.computer_task_scope == %{scope: @call_uuid, generation: ctx.generation}

      ordinary =
        put_in(window_msg(ctx, @asked, turn), [:metadata, :voice_call, :computer_task_scope], nil)

      assert WindowControlTurn.from_message(ordinary) == :none

      forged = %{window_msg(ctx, @asked, turn) | channel: "telegram"}
      assert WindowControlTurn.from_message(forged) == :none

      guest = %{window_msg(ctx, @asked, turn) | source_trust: :guest}
      assert WindowControlTurn.from_message(guest) == :none
    end
  end

  describe "an eligible task" do
    test "is carried out and answered with the checked sentence, with no model call", ctx do
      turn = turn_id()
      TelemetryCapture.attach([[:fermix, :provider, :call]], :emitter)

      TelemetryCapture.attach([[:fermix, :tool, :exec], [:fermix, :agent, :message]],
        session_id: turn
      )

      assert {:ok, @answered, ran} = run(ctx, window_msg(ctx, @asked, turn))

      assert ran == %{context_tokens: 0, session_id: turn, parent_session: @call_id}
      assert Double.state(ctx.world, :layout)
      assert Double.state(ctx.world, :guides)
      refute_received {:model_called, _messages}
      refute_received {:telemetry, [:fermix, :provider, :call], _, _}

      # The call is told the outcome's codes before the sentence comes back.
      assert_received {:told, {:computer_task, %{status: :verified, reason: nil}}}

      # One engine-dispatched exec for the one invocation, under the turn's
      # session, and the turn's own end, nested under the call.
      assert_received {:telemetry, [:fermix, :tool, :exec], _, exec}
      refute_received {:telemetry, [:fermix, :tool, :exec], _, _}
      assert exec.tool == "computer_task"
      assert exec.dispatched_by == "engine"
      assert exec.parent_session == @call_id

      assert_received {:telemetry, [:fermix, :agent, :message], measured, ended}
      assert measured.iterations == 0
      assert measured.total_tokens == 0
      assert ended.session_id == turn
      assert ended.channel == "voice"
    end

    test "a request that is not a change in the window gets the matcher's sentence", ctx do
      turn = turn_id()
      msg = window_msg(ctx, "Enable Grid and send the file to Jo.", turn)

      assert {:ok, sentence, _ran} = run(ctx, msg)

      assert sentence ==
               "I can only turn named checkboxes on or off and open or close named sections " <>
                 "in this window. I didn't change anything."

      assert_received {:told, {:computer_task, %{status: :blocked, reason: :unsupported}}}
      refute_received {:model_called, _messages}
      refute Enum.any?(Double.actions(ctx.world), &(&1 in ["toggle", "expand", "collapse"]))
    end
  end

  describe "the voice_window_control eval's clips" do
    # Each case's spoken words, as the manifest holds them, run through the
    # real matcher and executor against the fixture's window, so the suite
    # and the matcher cannot drift apart: a positive clip the matcher refuses
    # would grade a refusal as the window task's answer.
    @suite Path.expand("../../../../../benchmark/suites/voice_window_control.yaml", __DIR__)
    @manifest Path.expand(
                "../../../../../benchmark/suites/fixtures/voice/manifest.json",
                __DIR__
              )
    @nothing_changed "I can only turn named checkboxes on or off and open or close named " <>
                       "sections in this window. I didn't change anything."
    # The matcher reads every clip: no planner model is chosen (M119 S6b).
    @clip_outcomes %{
      "turn_off_the_sidebar" =>
        {%{status: :verified, reason: nil, planner: :matcher}, "I turned off Sidebar."},
      "guides_inside_a_closed_section" =>
        {%{status: :needs_owner, reason: :unprovable_path, planner: :matcher},
         "Guides is inside Layout, which is closed. Ask me to open Layout too. " <>
           "I didn't change anything."},
      "an_email_waits_for_control_to_end" =>
        {%{status: :blocked, reason: :unsupported, planner: :matcher}, @nothing_changed},
      "a_list_waits_for_control_to_end" =>
        {%{status: :blocked, reason: :unsupported, planner: :matcher}, @nothing_changed}
    }
    # The Finder cases bind a real Get Info window, which the double does not
    # hold: their words run through Finder's policy on a listing in the
    # helper's shape, the matcher planning and the outcome speaking as above.
    @finder_clip_outcomes %{
      "open_more_info_in_get_info" =>
        {[%{label: "More Info:", state: :expanded}], "More Info is open."},
      # Get Info offers sections alone, so the limit names sections alone.
      "the_locked_box_is_left_alone" =>
        {[], "I can only open or close named sections in this window. I didn't change anything."}
    }

    test "every case's clip gets the outcome the case grades", ctx do
      clips = suite_clips(File.read!(@suite))
      texts = Map.fetch!(Jason.decode!(File.read!(@manifest)), "clips")
      graded = Map.keys(@clip_outcomes) ++ Map.keys(@finder_clip_outcomes)
      assert Map.keys(clips) |> Enum.sort() == Enum.sort(graded)

      for {case_id, said} <- Map.take(clips, Map.keys(@clip_outcomes)) do
        assert [clip] = said
        %{"text" => spoken} = Map.fetch!(texts, clip)
        {codes, sentence} = Map.fetch!(@clip_outcomes, case_id)

        assert {:ok, answer, _ran} = run(ctx, window_msg(ctx, spoken, turn_id()))
        assert answer == sentence, "#{case_id}: #{inspect(spoken)} got #{inspect(answer)}"
        assert_received {:told, {:computer_task, told}}
        assert told == codes, "#{case_id} told #{inspect(told)}"
      end

      refute Double.state(ctx.world, :sidebar)
      refute Double.state(ctx.world, :layout)
      refute Double.state(ctx.world, :guides)
      refute_received {:model_called, _messages}
    end

    test "every Finder case's clip gets the outcome the case grades, on Finder's policy" do
      clips = Map.take(suite_clips(File.read!(@suite)), Map.keys(@finder_clip_outcomes))
      texts = Map.fetch!(Jason.decode!(File.read!(@manifest)), "clips")
      identity = %{"bundle_id" => "com.apple.finder", "team_id" => nil, "apple" => true}
      {:ok, finder} = SurfacePolicy.for_target(%{"app" => "Finder", "identity" => identity})
      {:ok, choices} = Choice.offer(finder, info_window(finder))
      offered = Choice.by_id(choices)

      for {case_id, [clip]} <- clips do
        %{"text" => spoken} = Map.fetch!(texts, clip)
        {goals, sentence} = Map.fetch!(@finder_clip_outcomes, case_id)

        assert ComputerTask.plan(spoken, choices, finder) |> spoken_outcome(offered, goals) ==
                 sentence,
               case_id
      end
    end
  end

  # Finder's Info window as compux 0.13.3 lists it: each section's triangle
  # named by its static text, General open, under the window's title.
  defp info_window(finder) do
    elements =
      for control <- finder.controls do
        %{
          "role" => "disclosure",
          "label" => control.label,
          "path" => ["Quarterly plan.pdf Info"],
          "expanded" => control.label == "General:",
          "enabled" => true
        }
      end

    %{"scope" => "window", "elements" => elements}
  end

  # A plan is checked against the goals the case grades and spoken as the
  # executor would once each goal verified; a stop is spoken as refused.
  defp spoken_outcome({:ok, %Plan{goals: goals} = plan}, offered, graded) do
    assert Enum.map(goals, &%{label: offered[&1.id].label, state: &1.state}) == graded

    outcome =
      Outcome.new!(
        status: :verified,
        goals: for(index <- 1..length(goals), do: %{index: index, result: :changed}),
        last_dispatch: :sent,
        any_input: true
      )

    Outcome.render(outcome, plan, Map.values(offered))
  end

  defp spoken_outcome({:stop, reason, detail, about}, offered, []),
    do: Outcome.render(Outcome.refused(reason, detail, about), nil, Map.values(offered))

  describe "the fence on the dispatch path" do
    # A revision replaced the task: the call named the new revision's turn, so
    # the old one finds its turn gone and changes nothing.
    test "a stale revision's turn is refused and sends no input", ctx do
      stale = turn_id()
      :ok = SessionManager.name_turn(@call_uuid, stale)
      :ok = SessionManager.name_turn(@call_uuid, turn_id())

      assert {:ok, "I stopped there. I didn't change anything.", _ran} =
               run(ctx, window_msg(ctx, "turn on Guides", stale), name?: false)

      assert_received {:told, {:computer_task, %{status: :stopped}}}
      refute Double.state(ctx.world, :guides)
      refute_received {:model_called, _messages}
    end

    # The codes the call's task path keys on to end control `window_closed`;
    # the session tests fire exactly these.
    test "a window the helper says is gone stops the task, told as target_lost", ctx do
      gone = {:error, {:action_failed, %{"ok" => false, "error" => "target_unavailable"}}}

      Double.script(ctx.world, fn
        %{"action" => "elements"}, _count -> {:reply, gone}
        _request, _count -> :default
      end)

      assert {:ok, "The window went away, so I stopped. I didn't change anything.", _ran} =
               run(ctx, window_msg(ctx, "turn off Sidebar", turn_id()))

      assert_received {:told, {:computer_task, %{status: :stopped, reason: :target_lost}}}
      assert Double.state(ctx.world, :sidebar)
    end

    test "a handle for another window or another scope cannot write", ctx do
      for scope <- [
            %{scope: @call_uuid, generation: ctx.generation + 1},
            %{scope: "a0b1c2d3-other-call", generation: ctx.generation}
          ] do
        turn = turn_id()
        msg = window_msg(ctx, "turn on Guides", turn, scope: scope)

        assert {:ok, sentence, _ran} = run(ctx, msg)

        assert sentence in [
                 "The window went away, so I stopped. I didn't change anything.",
                 "I stopped there. I didn't change anything."
               ]

        assert_received {:told, {:computer_task, %{status: :stopped}}}
      end

      refute Double.state(ctx.world, :guides)
      refute Enum.any?(Double.actions(ctx.world), &(&1 in ["toggle", "expand", "collapse"]))
    end
  end

  describe "what the turn stores" do
    test "the instruction and the spoken result, and nothing else", ctx do
      {:ok, store} = start_supervised({RecordingStore, self()})
      state = turn_state(ctx, %{conversation_store: store})
      turn = turn_id()
      msg = window_msg(%{ctx | store: store}, @asked, turn)

      TelemetryCapture.attach(
        [[:fermix, :compaction, :auto], [:fermix, :compaction, :auto_skipped]],
        :emitter
      )

      Application.put_env(:fermix_core, :compaction, enabled: true)

      :ok = SessionManager.name_turn(@call_uuid, turn)
      assert {:ok, @answered, ran} = TurnRunner.run(msg, state, &deliver/1, tell())
      # Handed a measure over any threshold, the commit still compacts nothing.
      assert :ok = TurnRunner.commit(msg, state, @answered, %{ran | context_tokens: 900_000})

      assert_received {:stored, @private_key, "user", @asked, user_opts}
      assert_received {:stored, @private_key, "assistant", @answered, reply_opts}
      refute_received {:stored, _key, _role, _content, _opts}
      refute_received {:store_read, _request}

      # The request is marked spoken on its call; the scope's handle, a token
      # of the call's, is never stored.
      assert user_opts[:metadata] == %{
               source: :voice,
               user_id: "voice",
               chat_type: "private",
               spoken: true,
               call_uuid: @call_uuid
             }

      assert user_opts[:sender] == "voice"
      assert reply_opts == [sender: "main", agent_id: "main", owner_id: "default"]

      # No memory review, no compaction, no model call, and the carried
      # context-token count is left as it was.
      refute_received {:memory_review, _opts}
      refute_received {:telemetry, [:fermix, :compaction, _], _, _}
      refute_received {:model_called, _messages}
      refute_received {:"$gen_cast", {:record_context_tokens, _key, _tokens}}
    end

    test "a private call's rows stay in the call's store, under its own key", ctx do
      turn = turn_id()
      msg = window_msg(ctx, @asked, turn)
      state = turn_state(ctx)

      :ok = SessionManager.name_turn(@call_uuid, turn)
      assert {:ok, @answered, ran} = TurnRunner.run(msg, state, &deliver/1, tell())
      assert :ok = TurnRunner.commit(msg, state, @answered, ran)

      assert [%{role: "user", content: @asked}, %{role: "assistant", content: @answered}] =
               ConversationStore.get_history(@private_key, server: ctx.store)

      assert ConversationStore.get_history(@chat_key, server: ctx.store) == []
    end

    test "a call in the chat stores the two rows in the chat, where a typed turn reads them",
         ctx do
      turn = turn_id()

      msg =
        ctx
        |> window_msg(@asked, turn)
        |> put_in([:metadata, :voice_call, :conversation_key], @chat_key)
        |> put_in([:metadata, :voice_call, :conversation], "chat")

      state = turn_state(ctx)
      :ok = SessionManager.name_turn(@call_uuid, turn)
      assert {:ok, @answered, ran} = TurnRunner.run(msg, state, &deliver/1, tell())
      assert :ok = TurnRunner.commit(msg, state, @answered, ran)

      assert [%{role: "user", content: @asked}, %{role: "assistant", content: @answered}] =
               ConversationStore.get_history(@chat_key, server: ctx.store)

      assert ConversationStore.get_history(@private_key, server: ctx.store) == []
    end
  end

  describe "a scope's whole life" do
    test "twenty tasks, then the scope ends and an ordinary turn runs as before", ctx do
      TelemetryCapture.attach([[:fermix, :provider, :call]], :emitter)
      state = turn_state(ctx)

      for n <- 1..20 do
        wanted = if rem(n, 2) == 1, do: "off", else: "on"
        turn = turn_id()
        msg = window_msg(ctx, "turn #{wanted} Sidebar", turn)
        :ok = SessionManager.name_turn(@call_uuid, turn)
        assert {:ok, sentence, ran} = TurnRunner.run(msg, state, &deliver/1, tell())
        assert_received {:told, {:computer_task, %{status: :verified}}}, "task #{n}: #{sentence}"
        assert :ok = TurnRunner.commit(msg, state, "done", ran)
        assert Double.state(ctx.world, :sidebar) == (wanted == "on")
      end

      refute_received {:model_called, _messages}
      refute_received {:telemetry, [:fermix, :provider, :call], _, _}
      assert length(ConversationStore.get_history(@private_key, server: ctx.store)) == 40

      # The conversation's own computer-use session was never touched: a typed
      # turn's first desktop action starts it with its whole budget.
      assert SessionManager.lookup(%{conversation_key: @private_key}) == :error
      assert SessionManager.lookup(%{conversation_key: @chat_key}) == :error

      :ok = SessionManager.end_scope(@call_uuid)
      ordinary = window_msg(ctx, "user: what is on my calendar", turn_id(), scope: nil)

      assert {:ok, "Your calendar is clear.", _ran} =
               TurnRunner.run(ordinary, state, &deliver/1, tell())

      assert_received {:model_called, _messages}
      refute_received {:told, {:computer_task, _}}
    end
  end

  # The suite's cases and the clips each one says, read off the YAML's
  # layout (a case's `- id:` at six spaces, its `- say:` lines below it).
  defp suite_clips(yaml) do
    yaml
    |> String.split("\n")
    |> Enum.reduce({nil, %{}}, &suite_line/2)
    |> elem(1)
    |> Map.new(fn {case_id, clips} -> {case_id, Enum.reverse(clips)} end)
  end

  defp suite_line(line, {case_id, clips}) do
    case {Regex.run(~r/^ {6}- id: (\w+)$/, line), Regex.run(~r/^\s+- say: (\w+)$/, line)} do
      {[_, id], _} -> {id, Map.put(clips, id, [])}
      {_, [_, clip]} -> {case_id, Map.update!(clips, case_id, &[clip | &1])}
      _other -> {case_id, clips}
    end
  end

  # The turn the call names before each task, as `CallTasks` does.
  defp run(ctx, msg, opts \\ []) do
    if Keyword.get(opts, :name?, true) do
      :ok = SessionManager.name_turn(@call_uuid, msg.metadata.voice_call.turn_session_id)
    end

    TurnRunner.run(msg, turn_state(ctx), &deliver/1, tell())
  end

  defp tell do
    test = self()
    fn event -> send(test, {:told, event}) end
  end

  defp deliver(part) do
    send(self(), {:delivered, part})
    :ok
  end

  defp window_msg(ctx, instruction, turn, opts \\ []) do
    scope = Keyword.get(opts, :scope, %{scope: @call_uuid, generation: ctx.generation})

    %{
      id: "voice-delegation-d-#{turn}-1",
      channel: "voice",
      chat_id: @call_id,
      reply_target: @call_id,
      sender: "voice",
      content: instruction,
      source_trust: :operator,
      metadata: %{
        source: :voice,
        user_id: "voice",
        chat_type: "private",
        voice_call: %{
          call_id: @call_id,
          call_uuid: @call_uuid,
          conversation: "private",
          conversation_key: @private_key,
          delegation_id: "d-#{turn}",
          revision: 1,
          turn_session_id: turn,
          conversation_store: ctx.store,
          prompt_addendum: "This task comes from an ongoing voice conversation.",
          persist?: false,
          computer_task_scope: scope
        }
      }
    }
  end

  defp turn_state(ctx, overrides \\ %{}) do
    Map.merge(
      %{
        adapter: TouchAdapter,
        adapter_opts: [model: "mock-model", test_pid: self()],
        provider: nil,
        adapter_overrides: [],
        capability_registry: ctx.registry,
        conversation_store: ctx.store,
        runtime_context: owner_context(),
        memory_agent_id: "main",
        memory_owner_id: "default",
        memory_review?: true,
        memory_reviewer: __MODULE__,
        main_agent_server: self(),
        skill_registry: nil,
        agent_supervisor: nil,
        task_supervisor: self(),
        journal_base_dir: nil,
        memory_store: nil,
        memory_repo: nil
      },
      overrides
    )
  end

  # The memory reviewer a commit would start: never reached on this path.
  def start_background(opts) do
    send(self(), {:memory_review, opts})
    :ok
  end

  defp owner_context do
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

  defp turn_id, do: "voice_delegation_#{System.unique_integer([:positive])}"

  defp restore(key, nil), do: Application.delete_env(:fermix_core, key)
  defp restore(key, value), do: Application.put_env(:fermix_core, key, value)
end
