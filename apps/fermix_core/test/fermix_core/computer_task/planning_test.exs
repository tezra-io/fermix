defmodule FermixCore.ComputerTask.PlanningTest do
  @moduledoc """
  Which of the matcher's refusals a planner model may read (M119 decision
  14 A): only the two `ComputerTask.Backing` lets a model's plan do beyond
  the matcher, so every other refusal, and every stop the design keeps from
  a model, stands as the matcher's. Of those two, only an instruction a plan
  could come of is sent (design section 06, no unrelated speech), and the
  planner path stops on more words than the matcher reads. The whole path,
  the executor's, is held in `executor_planner_test.exs`; here the read is
  driven directly, the entry's adapter stubbed at the HTTP layer.
  """

  use ExUnit.Case, async: true

  alias FermixCore.ComputerTask
  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Matcher
  alias FermixCore.ComputerTask.Operation
  alias FermixCore.ComputerTask.Plan
  alias FermixCore.ComputerTask.Planner
  alias FermixCore.ComputerTask.PlannerModels
  alias FermixCore.ComputerTask.PlannerRequest
  alias FermixCore.ComputerTask.Planning
  alias FermixCore.ComputerTask.SurfacePolicy

  @entry :openrouter_qwen_4_35b
  @id "openrouter_qwen_4_35b"
  # How long a call waits on the stubbed answer: the planner's own five
  # seconds race a real clock, and a busy runner can lose that race.
  @arrival_ms 10_000

  # An invented window: a section holding two checkboxes, a checkbox of its
  # own, and one whose label holds a word the planner path stops on.
  defp window do
    [
      choice(1, "Layout", :disclosure, []),
      choice(2, "Grid", :toggle, ["Layout"], 1),
      choice(3, "Guides", :toggle, ["Layout"], 1),
      choice(4, "Sidebar", :toggle, []),
      choice(5, "Skip intro", :toggle, [])
    ]
  end

  defp choice(id, label, operation, path, parent \\ nil) do
    %Choice{
      id: id,
      role: hd(Operation.roles(operation)),
      label: label,
      path: path,
      operation: operation,
      states: Operation.states(operation),
      parent: parent,
      evidence: :present
    }
  end

  defp withheld(instruction), do: Planning.withheld(instruction, window(), [])

  defp policy,
    do: %SurfacePolicy{
      id: "planning_test",
      app: {:named, "PlanningTest"},
      window: "Planning Test",
      title: :exact,
      controls: []
    }

  defp read(instruction, opts) do
    {choices, opts} = Keyword.pop(opts, :choices, window())

    defaults = [
      chosen: @id,
      offered: [@entry],
      remaining_ms: 10_000,
      session_id: "voice_delegation_77",
      parent_session: "voice_live:7",
      yield_fn: &arrival/2
    ]

    Planning.read(instruction, choices, policy(), Keyword.merge(defaults, opts))
  end

  defp arrival(task, _budget_ms), do: Task.yield(task, @arrival_ms)

  # The entry's real route, its HTTP layer stubbed: every request it sends
  # reaches the test as `{:request, body}`.
  defp route(respond) do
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

  defp chat_body(message) do
    %{
      "model" => "qwen/qwen4-35b-a3b",
      "choices" => [%{"message" => Map.merge(%{"role" => "assistant"}, message)}],
      "usage" => %{"prompt_tokens" => 280, "completion_tokens" => 40, "total_tokens" => 320}
    }
  end

  # An answer that plans Sidebar off, under the id the request offered it by.
  defp sidebar_off(conn, %{"messages" => messages}) do
    user = Enum.find(messages, &(&1["role"] == "user"))["content"]
    [_line, id] = Regex.run(~r/^(\d+) \| Sidebar \|/m, user)

    goal = %{
      id: String.to_integer(id),
      state: "off",
      control_words: "Sidebar",
      state_words: "off"
    }

    Req.Test.json(conn, chat_body(%{"content" => Jason.encode!(%{goals: [goal], stop: "none"})}))
  end

  test "words the matcher has no meaning for, and a state said once for a list, and no other" do
    assert Planning.plannable() == [{:unsupported, :leftover_word}, {:ambiguous, :no_state}]

    for {reason, detail} <- Planning.plannable() do
      assert detail in Map.fetch!(Matcher.details(), reason)
    end
  end

  test "a model is sent only a refusal it may read that nothing withholds, never a plan" do
    for {instruction, sent} <- [
          {"Could you put Sidebar off for me.", true},
          {"Turn Sidebar and Grid off.", true},
          {"Turn on Sidebar.", false},
          {"Is Sidebar on?", false},
          {"Avoid turning Sidebar off.", false},
          {"Could you expand Sidebar for me.", false}
        ] do
      matcher = ComputerTask.plan(instruction, window(), policy())
      assert Planning.sent?(matcher, instruction, window(), []) == sent, instruction
    end
  end

  test "a question, a cut-off request, a condition, a negation or a reference is never one" do
    kept = [
      {:ambiguous, :question},
      {:ambiguous, :truncated},
      {:unsupported, :condition},
      {:ambiguous, :negation},
      {:ambiguous, :pronoun}
    ]

    for stop <- kept, do: refute(stop in Planning.plannable(), inspect(stop))
  end

  describe "what is sent" do
    test "a control the window offers, named, and a state word outside every name" do
      assert withheld("Could you put Sidebar off for me.") == nil
      assert withheld("Turn Sidebar and Grid off.") == nil
    end

    test "speech that names no control the window offers is not" do
      assert withheld("Remind me to call the dentist about the invoice at three.") == :no_control
      assert withheld("Could you put the lights off for me.") == :no_control
    end

    test "a control named with no state word anywhere is not" do
      assert withheld("Sidebar.") == :no_state_word
      assert withheld("Could you do Sidebar for me.") == :no_state_word
    end

    test "a state word no named control's operation has is no state word" do
      assert withheld("Could you expand Sidebar for me.") == :no_state_word
      assert withheld("Could you put Grid open for me.") == :no_state_word
      assert withheld("Could you expand Layout for me.") == nil
      assert withheld("Could you show Layout and Sidebar for me.") == nil
    end

    test "the matcher's own stops keep their own class" do
      assert withheld("Is Sidebar on?") == :question
      assert withheld("If Grid is on, put Sidebar off for me.") == :condition
      assert withheld("Kindly don't put Sidebar off.") == :negation
      assert withheld("Please flip it off.") == :pronoun
    end

    test "a word that inverts a clause, or makes it wait on another, stops the planner path" do
      assert withheld("Avoid turning Sidebar off.") == :negation
      assert withheld("Put Grid on instead of Sidebar.") == :negation
      assert withheld("Undo putting Sidebar off.") == :negation
      assert withheld("Turn Sidebar off after Grid is on.") == :condition
      assert withheld("Put Sidebar off as soon as Grid is on.") == :condition
      assert withheld("Put Sidebar off before Grid.") == :condition
    end

    # A condition or a reason that names a second control can only end in a
    # refusal or a wrong write: `Backing` refuses the right plan, which leaves
    # that control out, and passes the plan that writes it.
    test "a condition or a reason the matcher does not list stops the planner path" do
      for instruction <- [
            "Turn Sidebar off in case Grid is on.",
            "Turn Sidebar off as long as Grid is on.",
            "Turn Sidebar off till Grid is on.",
            "Turn Sidebar off 'til Grid is on.",
            "Turn Sidebar off because Grid is on.",
            "Turn Sidebar off since Grid is on."
          ] do
        assert withheld(instruction) == :condition, instruction
      end

      assert withheld("Forget turning Sidebar off.") == :negation
    end

    test "a question said without its mark stops the planner path, by its first word" do
      for instruction <- [
            "Is Sidebar off",
            "Why is Sidebar off",
            "Did you turn Sidebar off",
            "Should I turn Sidebar off",
            "Okay, is Sidebar off",
            "Um, which of Grid and Guides is on"
          ] do
        assert withheld(instruction) == :question, instruction
      end

      assert withheld("Make sure Sidebar is off.") == nil
      assert withheld("Could you put Sidebar off, the room is bright.") == nil
    end

    test "a question asked as a request stops the planner path wherever it opens" do
      for instruction <- [
            "Tell me whether Sidebar is on.",
            "Let me know whether Grid is off."
          ] do
        assert withheld(instruction) == :question, instruction
      end
    end

    test "every such word is one the matcher reads as nothing of its own, each in one class" do
      stops = Planning.planner_stops()

      assert stops |> Map.values() |> Enum.uniq() |> Enum.sort() ==
               [:condition, :negation, :question]

      for {word, class} <- stops do
        assert Matcher.kind(word) == :leftover, word
        assert withheld("Please #{word} Sidebar off now.") == class, word
      end

      for word <- Planning.question_words() do
        assert Matcher.kind(word) == :leftover, word
        assert withheld("#{word} Sidebar off") == :question, word
        refute Map.has_key?(stops, word), word
      end
    end

    test "a word that is part of an offered control's name stops nothing" do
      assert Map.has_key?(Planning.planner_stops(), "skip")
      assert withheld("Could you put Skip intro off for me.") == nil

      for word <- Map.keys(Planning.planner_stops()) ++ Planning.question_words() do
        label = String.capitalize(word) <> " panel"
        choices = window() ++ [choice(6, label, :toggle, [])]
        assert Planning.withheld("#{label} off, please.", choices, []) == nil, label
      end
    end
  end

  describe "reading" do
    test "a refusal's own words reach the owner on one line, at most 280 characters" do
      words = String.duplicate("This   app\n cannot be run from here. ", 20)

      route =
        route(fn conn, _body ->
          Req.Test.json(conn, chat_body(%{"content" => nil, "refusal" => words}))
        end)

      read = read("Could you put Sidebar off for me.", route: route)

      assert {:stop, :planner_failed, :refused, []} = read.result
      assert read.planner == @id
      assert String.length(read.words) == 280
      assert String.starts_with?(read.words, "This app cannot be run from here. This app")
      refute read.words =~ ~r/\s\s|\n/
      assert_received {:request, _body}
    end

    test "more control data than a request may carry is refused intact, and nothing is sent" do
      long = String.duplicate("Show the full detail of every item ", 6)
      padding = for id <- 6..Choice.max_choices(), do: choice(id, "#{long}#{id}", :toggle, [])
      wide = window() ++ padding
      assert byte_size(PlannerRequest.controls(wide)) > PlannerRequest.max_control_bytes()

      read =
        read("Could you put Sidebar off for me.", choices: wide, route: route(&sidebar_off/2))

      assert read.result == {:stop, :too_much_control_data, nil, []}
      assert read.planner == @id
      assert read.attempt == nil
      refute_received {:request, _body}
    end

    test "the call is sent only with the planner's whole budget left" do
      route = route(&sidebar_off/2)
      budget = Planner.budget_ms()

      short = read("Could you put Sidebar off for me.", route: route, remaining_ms: budget - 1)

      assert short.result == :no_time
      assert short.planner == @id
      refute_received {:request, _body}

      whole = read("Could you put Sidebar off for me.", route: route, remaining_ms: budget)

      assert {:ok, %Plan{goals: [%{id: 4, state: :off}]}} = whole.result
      assert_received {:request, _body}
    end

    test "time left that is not a whole count of milliseconds fails loud" do
      route = route(&sidebar_off/2)

      for remaining <- [nil, 6_000.0, "6000"] do
        assert_raise ArgumentError, fn ->
          read("Could you put Sidebar off for me.", route: route, remaining_ms: remaining)
        end
      end

      refute_received {:request, _body}
    end

    test "a provider not set up is named, so the owner hears which" do
      not_set_up = fn @entry -> {:error, {:not_set_up, :openrouter}} end

      read = read("Could you put Sidebar off for me.", route: not_set_up)

      assert read.result == {:stop, :planner_unavailable, :not_set_up, []}
      assert read.provider == :openrouter
      assert read.planner == @id
    end

    test "an instruction the planner path keeps is the matcher's own refusal, by the matcher" do
      untouched = fn entry -> flunk("the route was read for #{inspect(entry)}") end

      for instruction <- [
            "Sidebar.",
            "Avoid turning Sidebar off.",
            "Kindly don't put Sidebar off."
          ] do
        read = read(instruction, route: untouched, offered: [])
        matcher = ComputerTask.plan(instruction, window(), policy())

        assert read.result == matcher, instruction
        assert read.planner == :matcher, instruction
        assert read.provider == nil
      end
    end
  end
end
