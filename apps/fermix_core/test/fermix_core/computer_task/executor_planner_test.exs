defmodule FermixCore.ComputerTask.ExecutorPlannerTest do
  @moduledoc """
  The planner model behind the matcher on the window-task path (M119
  decision 14 A, section 08): the matcher reads first, and a chosen entry is
  asked once, only for a command the matcher refused for a reason a planner
  may take, and only once it is still offered and its provider still set up.

  The offered list and the route are handed in (`:planner`), the build's own
  list stays empty, and the entry's real adapter is stubbed at the HTTP
  layer: every request it sends reaches the test as `{:request, body}`, and
  a route that must not be read fails the test when it is. Every helper
  reply is the window-control double's. async: false, because the
  computer-use tree is one per VM.
  """

  use ExUnit.Case, async: false

  alias FermixCore.ComputerTask.Executor
  alias FermixCore.ComputerTask.Outcome
  alias FermixCore.ComputerTask.PlannerModels
  alias FermixCore.ComputerUse.Config
  alias FermixCore.ComputerUse.SessionManager
  alias FermixCore.ComputerUse.Supervisor, as: CuSupervisor
  alias FermixTestSupport.WindowControlDouble, as: Double

  @scope "scope-6b40"
  @entry :openrouter_qwen_4_35b
  @id "openrouter_qwen_4_35b"
  # How long the planner's deadline waits on the stubbed call: its own five
  # seconds race a real clock, and a busy runner can lose that race.
  @arrival_ms 10_000

  setup do
    world = start_supervised!(Double.child_spec(self()))
    owner = start_supervised!(%{id: :owner, start: {Agent, :start_link, [fn -> nil end]}})
    clock = start_supervised!(%{id: :clock, start: {Agent, :start_link, [fn -> 0 end]}})
    start_supervised!(CuSupervisor)

    {:ok, _opened} =
      SessionManager.ensure_scope(Config.normalize(enabled: true), turn("voice_delegation_600"),
        scope: @scope,
        owner: owner,
        window_id: Double.window_id(),
        parent_session: "voice_live:62",
        driver: Double.driver(world)
      )

    %{world: world, clock: clock}
  end

  defp turn(id) do
    %{
      computer_use_origin: :voice,
      session_id: id,
      parent_session: "voice_live:62",
      agent_name: "main",
      source_trust: :operator
    }
  end

  defp chosen(id \\ @id), do: Config.normalize(enabled: true, window_planner: id)

  # One task as the call runs it, the planner's seams handed in.
  defp task(ctx, instruction, config, planner, handle \\ %{}) do
    id = "voice_delegation_#{System.unique_integer([:positive])}"
    :ok = SessionManager.name_turn(@scope, id)

    context =
      Map.put(turn(id), :computer_task_scope, Map.merge(%{scope: @scope, generation: 1}, handle))

    now = fn -> Agent.get(ctx.clock, & &1) end

    Executor.run(instruction, context,
      config: config,
      now_ms: now,
      planner: Keyword.merge([clock: now, yield_fn: &arrival/2], planner)
    )
  end

  defp arrival(task, _budget_ms), do: Task.yield(task, @arrival_ms)

  defp said(result), do: Outcome.render(result.outcome, result.plan, result.choices)

  # The entry's real route, its HTTP layer stubbed.
  defp ready(respond) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)
      send(test, {:request, body})
      respond.(conn, body)
    end)

    fn @entry ->
      {:ok, route} = PlannerModels.route(@entry, api_key: "sk-test")
      {:ok, %{route | opts: Keyword.put(route.opts, :req_options, plug: {Req.Test, __MODULE__})}}
    end
  end

  # A route no admission may read here.
  defp untouched(entry), do: flunk("the planner's route was read for #{inspect(entry)}")

  defp offered(route), do: [offered: [@entry], route: route]

  # A chat completions answer whose goals name the window's controls by the
  # ids the request offered them under.
  defp planning(goals) do
    fn conn, body ->
      user = user_content(body)

      said =
        Enum.map(goals, fn {label, state, control, words} ->
          goal(user, label, state, control, words)
        end)

      Req.Test.json(conn, chat_body(%{"content" => Jason.encode!(%{goals: said, stop: "none"})}))
    end
  end

  defp goal(user, label, state, control_words, state_words) do
    [_line, id] = Regex.run(~r/^(\d+) \| (?:[^|\n]+ \/ )?#{label} \|/m, user)

    %{
      id: String.to_integer(id),
      state: state,
      control_words: control_words,
      state_words: state_words
    }
  end

  defp user_content(%{"messages" => messages}),
    do: Enum.find(messages, &(&1["role"] == "user"))["content"]

  defp chat_body(message) do
    %{
      "model" => "qwen/qwen4-35b-a3b",
      "choices" => [%{"message" => Map.merge(%{"role" => "assistant"}, message)}],
      "usage" => %{"prompt_tokens" => 280, "completion_tokens" => 40, "total_tokens" => 320}
    }
  end

  defp one_request do
    assert_received {:request, body}
    refute_received {:request, _another}
    body
  end

  describe "the matcher reads first" do
    test "a task refused before anything was read names no planner", ctx do
      off = Config.normalize(enabled: false, window_planner: @id)

      result = task(ctx, "Could you put Sidebar off for me.", off, offered(&untouched/1))

      assert %Outcome{reason: :not_allowed, detail: :computer_use_off} = result.outcome
      assert result.planner == nil
      assert result.planner_ms == nil
      refute_received {:request, _body}
    end

    test "a command the matcher reads asks no model and reads no route", ctx do
      result = task(ctx, "Turn off Sidebar.", chosen(), offered(&untouched/1))

      assert result.outcome.status == :verified
      assert result.planner == :matcher
      assert result.planner_ms == nil
      refute Double.state(ctx.world, :sidebar)
      refute_received {:request, _body}
    end

    test "with None, a command the matcher cannot read is its refusal, and nothing is asked",
         ctx do
      result = task(ctx, "Could you put Sidebar off for me.", chosen(nil), offered(&untouched/1))

      assert %Outcome{reason: :unsupported, detail: :leftover_word} = result.outcome
      assert result.planner == :matcher
      assert Double.state(ctx.world, :sidebar)
      refute_received {:request, _body}
    end

    # The matcher's refusal is the same whatever is saved: a stop on the
    # planner path keeps the matcher's own code, never one of its own.
    test "a question, a condition, a negation or a reference never reaches the planner", ctx do
      for instruction <- [
            "Is Sidebar on?",
            "If Snapping is off, flip Sidebar off.",
            "Kindly don't flip Sidebar off.",
            "Please never flip Sidebar off.",
            "Please flip it off.",
            "Could you put the other one off for me."
          ] do
        none = task(ctx, instruction, chosen(nil), offered(&untouched/1))

        for planner <- [offered(&untouched/1), [offered: [], route: &untouched/1]] do
          result = task(ctx, instruction, chosen(), planner)

          assert result.outcome == none.outcome, instruction
          assert result.planner == :matcher, instruction
          assert result.outcome.any_input == false
        end
      end

      assert Double.state(ctx.world, :sidebar)
      refute_received {:request, _body}
    end

    # Design section 06: no unrelated speech reaches a provider, and no call
    # is made that no plan could come of (`Backing` needs a whole offered
    # name and a state word of the owner's that its control can take).
    test "speech naming no control, or a control with no state word, is never sent", ctx do
      route = ready(planning([{"Sidebar", "off", "Sidebar", "off"}]))

      for instruction <- [
            "Remind me to call the dentist about the invoice at three.",
            "Sidebar.",
            "Could you expand Sidebar for me."
          ] do
        none = task(ctx, instruction, chosen(nil), offered(&untouched/1))
        assert none.outcome.reason in [:unsupported, :ambiguous]

        for planner <- [offered(route), [offered: [], route: &untouched/1]] do
          result = task(ctx, instruction, chosen(), planner)

          assert result.outcome == none.outcome, instruction
          assert said(result) == said(none)
          assert result.planner == :matcher
        end
      end

      assert said(task(ctx, "Sidebar.", chosen(), offered(route))) =~ "Sidebar"
      assert Double.state(ctx.world, :sidebar)
      refute_received {:request, _body}
    end

    # Words the matcher's lists lack: a model that read "Avoid turning
    # Sidebar off" as Sidebar off, or "in case Snapping is on" as Snapping
    # on, would be backed, and so would a question left without its mark
    # read as a command, so the path stops first.
    test "a word that inverts a clause, makes it wait on another, or asks keeps the planner out",
         ctx do
      Double.set(ctx.world, :snapping, :enabled, true)

      route =
        ready(
          planning([{"Sidebar", "off", "Sidebar", "off"}, {"Snapping", "on", "Snapping", "on"}])
        )

      for instruction <- [
            "Avoid turning Sidebar off.",
            "Forget turning Sidebar off.",
            "Turn Sidebar off after Snapping is on.",
            "Turn Sidebar off in case Snapping is on.",
            "Turn Sidebar off because Snapping is on.",
            "Is Sidebar off and Snapping on"
          ] do
        none = task(ctx, instruction, chosen(nil), offered(&untouched/1))
        result = task(ctx, instruction, chosen(), offered(route))

        assert result.outcome == none.outcome, instruction
        assert result.planner == :matcher
      end

      assert Double.state(ctx.world, :sidebar)
      refute Double.state(ctx.world, :snapping)
      refute_received {:request, _body}
    end
  end

  describe "the planner model behind the matcher" do
    test "words the matcher has no meaning for are planned by one call to the chosen entry",
         ctx do
      route = ready(planning([{"Sidebar", "off", "Sidebar", "off"}]))
      instruction = "Could you put Sidebar off for me."

      result = task(ctx, instruction, chosen(), offered(route))

      assert result.outcome.status == :verified
      assert said(result) == "I turned off Sidebar."
      refute Double.state(ctx.world, :sidebar)
      assert result.planner == @id
      assert result.planner_ms == 0

      # The planner is sent the instruction and the offered controls'
      # labels and states, and nothing else of the window.
      body = one_request()
      user = user_content(body)
      assert String.ends_with?(user, "\n\nInstruction: " <> instruction)
      refute user =~ "Window Control Fixture"
      refute user =~ "WindowControlFixture"
    end

    test "a state said once for a list goes to the planner, once", ctx do
      Double.set(ctx.world, :snapping, :enabled, true)

      route =
        ready(
          planning([{"Sidebar", "off", "Sidebar", "off"}, {"Snapping", "off", "Snapping", "off"}])
        )

      result = task(ctx, "Turn Sidebar and Snapping off.", chosen(), offered(route))

      assert result.outcome.status == :verified
      assert result.planner == @id
      refute Double.state(ctx.world, :sidebar)
      one_request()
    end

    test "a plan the owner's words do not back is refused before any input, after its one call",
         ctx do
      route = ready(planning([{"Layout", "expanded", "Sidebar", "off"}]))

      result = task(ctx, "Could you put Sidebar off for me.", chosen(), offered(route))

      assert %Outcome{reason: :unbacked_goal, any_input: false} = result.outcome
      assert result.planner == @id
      assert Double.state(ctx.world, :sidebar)
      one_request()
    end
  end

  describe "the admission check before the call" do
    test "an entry no longer offered is refused before any route is read or call made", ctx do
      for planner <- [
            [offered: [], route: &untouched/1],
            [offered: [:mistral_5_flash], route: &untouched/1]
          ] do
        result = task(ctx, "Could you put Sidebar off for me.", chosen(), planner)

        assert %Outcome{status: :blocked, reason: :planner_unavailable, detail: :dropped} =
                 result.outcome

        assert result.planner == @id
        assert said(result) =~ "no longer offered"
      end

      assert Double.state(ctx.world, :sidebar)
      refute_received {:request, _body}
    end

    test "an entry whose provider is not set up is refused with its own sentence, nothing sent",
         ctx do
      not_set_up = fn @entry -> {:error, {:not_set_up, :openrouter}} end

      result = task(ctx, "Could you put Sidebar off for me.", chosen(), offered(not_set_up))

      assert %Outcome{reason: :planner_unavailable, detail: :not_set_up} = result.outcome
      assert result.outcome.provider == :openrouter
      assert result.planner == @id
      assert said(result) =~ "OpenRouter isn't set up"
      refute_received {:request, _body}
    end

    test "too little time left for the call ends the task before it is sent", ctx do
      route = ready(planning([{"Sidebar", "off", "Sidebar", "off"}]))

      result =
        task(ctx, "Could you put Sidebar off for me.", chosen(), offered(route), %{
          deadline_ms: 4_000
        })

      assert %Outcome{status: :failed, reason: :timeout, any_input: false} = result.outcome
      assert result.planner == @id
      refute_received {:request, _body}
    end

    test "a stray ID no candidate has is refused as no longer offered", ctx do
      result =
        task(
          ctx,
          "Could you put Sidebar off for me.",
          chosen("retired_entry_9"),
          offered(&untouched/1)
        )

      assert %Outcome{reason: :planner_unavailable, detail: :dropped} = result.outcome
      assert result.planner == "retired_entry_9"
      refute_received {:request, _body}
    end
  end

  describe "a call that ends without a plan" do
    test "a refusal reaches the owner in the vendor's own words", ctx do
      words = "I can't operate controls in that app."

      route =
        ready(fn conn, _body ->
          Req.Test.json(conn, chat_body(%{"content" => nil, "refusal" => words}))
        end)

      result = task(ctx, "Could you put Sidebar off for me.", chosen(), offered(route))

      assert %Outcome{reason: :planner_failed, detail: :refused, words: ^words} = result.outcome
      assert said(result) =~ words
      assert Double.state(ctx.world, :sidebar)
      one_request()
    end

    test "a provider's error reaches the owner in its own words", ctx do
      route =
        ready(fn conn, _body ->
          conn
          |> Plug.Conn.put_status(402)
          |> Req.Test.json(%{"error" => %{"message" => "This key has run out of credit."}})
        end)

      result = task(ctx, "Could you put Sidebar off for me.", chosen(), offered(route))

      assert %Outcome{reason: :planner_failed, detail: :provider_error} = result.outcome
      assert said(result) =~ "This key has run out of credit."
      one_request()
    end
  end
end
