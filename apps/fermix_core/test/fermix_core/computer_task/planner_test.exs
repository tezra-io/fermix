defmodule FermixCore.ComputerTask.PlannerTest do
  @moduledoc """
  The planner model's one call (M119 section 05, "When the planner model is
  added"; decision 16): the request goes through the entry's own adapter,
  stubbed at the HTTP layer, and the answer meets the validator and the
  words-back-each-goal check before it is a plan.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Operation
  alias FermixCore.ComputerTask.Plan
  alias FermixCore.ComputerTask.Planner
  alias FermixCore.ComputerTask.PlannerModels
  alias FermixCore.ComputerTask.PlannerRequest
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.WatchedProcess

  @call [:fermix, :provider, :call]
  # How long a test not about the wall bound waits on the call: the planner's
  # own five seconds race a real clock, and a busy runner can lose that race.
  @arrival_ms 10_000

  # An invented window: a section holding two checkboxes, and one checkbox of
  # its own.
  defp window do
    [
      choice(1, "Layout", :disclosure, []),
      choice(2, "Grid", :toggle, ["Layout"], 1),
      choice(3, "Guides", :toggle, ["Layout"], 1),
      choice(4, "Sidebar", :toggle, [])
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

  defp subject(id), do: [Choice.subject(Enum.find(window(), &(&1.id == id)))]

  # A reviewed control the window does not show now.
  defp unseen(label, path),
    do: %{role: hd(Operation.roles(:toggle)), label: label, path: path, operation: :toggle}

  defp answer(goals, stop \\ "none"), do: Jason.encode!(%{goals: goals, stop: stop})

  defp goal(id, state, control_words, state_words),
    do: %{id: id, state: state, control_words: control_words, state_words: state_words}

  # --- each family's answer, as its API sends it ---

  defp anthropic_body(text, extra \\ %{}) do
    Map.merge(
      %{
        "id" => "msg_41",
        "model" => "claude-haiku-5-5",
        "stop_reason" => "end_turn",
        "content" => [%{"type" => "text", "text" => text}],
        "usage" => %{"input_tokens" => 310, "output_tokens" => 42}
      },
      extra
    )
  end

  defp responses_body(text) do
    %{
      "model" => "gpt-6.1-terra",
      "output" => [
        %{
          "type" => "message",
          "id" => "msg_52",
          "content" => [%{"type" => "output_text", "text" => text}]
        }
      ],
      "usage" => %{"input_tokens" => 310, "output_tokens" => 42}
    }
  end

  defp chat_body(message, completion_tokens \\ 42) do
    %{
      "model" => "qwen/qwen4-35b-a3b",
      "choices" => [%{"message" => Map.merge(%{"role" => "assistant"}, message)}],
      "usage" => %{
        "prompt_tokens" => 310,
        "completion_tokens" => completion_tokens,
        "total_tokens" => 310 + completion_tokens
      }
    }
  end

  # --- the call ---

  # The entry's real route, with the HTTP layer stubbed: every request the
  # adapter sends reaches the test as `{:request, body}`.
  defp route(entry, respond) do
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      send(parent, {:request, Jason.decode!(raw)})
      respond.(conn)
    end)

    {:ok, route} = PlannerModels.route(entry, api_key: "sk-test")
    %{route | opts: Keyword.put(route.opts, :req_options, plug: {Req.Test, __MODULE__})}
  end

  defp json(body), do: fn conn -> Req.Test.json(conn, body) end

  # A connect that never completes: the request reaches no server, and only
  # the deadline ends it. The process it stalls in reports itself first.
  defp stalled_connect do
    test = self()

    fn _conn ->
      send(test, {:stalled, self()})

      receive do
        :never -> raise "a stalled connect has no answer"
      after
        60_000 -> raise "the stalled connect outlived its deadline"
      end
    end
  end

  defp plan(instruction, route, opts \\ []) do
    {unseen, opts} = Keyword.pop(opts, :unseen, [])
    opts = Keyword.merge(correlation() ++ [yield_fn: &arrival/2], opts)
    Planner.plan(instruction, window(), unseen, route, opts)
  end

  defp arrival(task, _budget_ms), do: Task.yield(task, @arrival_ms)

  defp correlation, do: [session_id: "voice_delegation_7", parent_session: "voice_live:3"]

  defp one_request do
    assert_receive {:request, body}
    refute_received {:request, _another}
    body
  end

  # A clock that reads each value in turn, owned by the test.
  defp clock(readings) do
    agent = start_supervised!(Supervisor.child_spec({Agent, fn -> readings end}, id: make_ref()))
    fn -> Agent.get_and_update(agent, fn [now | rest] -> {now, rest} end) end
  end

  describe "a plan" do
    test "the validator and the owner's words both back comes back checked" do
      route = route(:openrouter_qwen_4_35b, json(chat_body(%{"content" => good_answer()})))

      assert {{:ok, %Plan{goals: goals}}, attempt} =
               plan("Expand Layout, then turn on Grid.", route)

      assert goals == [%{id: 1, state: :expanded}, %{id: 2, state: :on}]
      assert attempt.entry == :openrouter_qwen_4_35b
      assert attempt.model == "qwen/qwen4-35b-a3b"
      assert attempt.usage.completion_tokens == 42
      assert is_integer(attempt.latency_ms) and attempt.latency_ms >= 0
      assert attempt.words == nil
      one_request()
    end

    test "the model that answered is recorded beside the one asked" do
      for {entry, body, answered} <- [
            {:anthropic_haiku_5_5, anthropic_body(good_answer()), "claude-haiku-5-5-20261104"},
            {:openai_terra_6_1, responses_body(good_answer()), "gpt-6.1-terra-2026-11-04"},
            {:openrouter_qwen_4_35b, chat_body(%{"content" => good_answer()}),
             "qwen/qwen4-35b-a3b-1104"}
          ] do
        route = route(entry, json(Map.put(body, "model", answered)))

        assert {{:ok, %Plan{}}, attempt} = plan("Expand Layout, then turn on Grid.", route)
        assert attempt.model == PlannerModels.model(entry), inspect(entry)
        assert attempt.answered_model == answered, inspect(entry)
        one_request()
      end
    end

    test "a section's goal is planned before the goals inside it, as the matcher orders them" do
      said = answer([goal(2, "on", "Grid", "Turn on"), goal(1, "expanded", "Layout", "expand")])
      route = route(:openrouter_qwen_4_35b, json(chat_body(%{"content" => said})))

      assert {{:ok, %Plan{goals: goals}}, _attempt} =
               plan("Turn on Grid and expand Layout.", route)

      assert goals == [%{id: 1, state: :expanded}, %{id: 2, state: :on}]
    end

    test "on each family's adapter" do
      for {entry, body} <- [
            anthropic_haiku_5_5: anthropic_body(good_answer()),
            openai_terra_6_1: responses_body(good_answer())
          ] do
        route = route(entry, json(body))

        assert {{:ok, %Plan{goals: [%{id: 1, state: :expanded}, %{id: 2, state: :on}]}}, _} =
                 plan("Expand Layout, then turn on Grid.", route)

        one_request()
      end
    end

    test "a stop the model chose ends the task before input" do
      for stop <- ["ambiguous", "unsupported"] do
        route = route(:openrouter_qwen_4_35b, json(chat_body(%{"content" => answer([], stop)})))

        assert {{:stop, :model_stop, detail, []}, %{words: nil}} = plan("Turn on Archive.", route)
        assert detail == String.to_existing_atom(stop)
      end
    end
  end

  defp good_answer do
    answer([goal(1, "expanded", "Layout", "Expand"), goal(2, "on", "Grid", "turn on")])
  end

  describe "an answer that is no plan" do
    test "an id the window did not offer meets the validator" do
      route =
        route(
          :openrouter_qwen_4_35b,
          json(chat_body(%{"content" => answer([goal(9, "on", "Grid", "Turn on")])}))
        )

      assert {{:stop, :unoffered_choice, nil, []}, _attempt} = plan("Turn on Grid.", route)
    end

    test "a goal the owner's words do not name is refused whole" do
      route =
        route(
          :openrouter_qwen_4_35b,
          json(chat_body(%{"content" => answer([goal(3, "on", "Grid", "Turn on")])}))
        )

      assert {{:stop, :unbacked_goal, :control, about}, _attempt} = plan("Turn on Grid.", route)
      assert about == subject(3)
    end

    test "a plan that leaves a clause of the command undone is refused whole" do
      route =
        route(
          :openrouter_qwen_4_35b,
          json(chat_body(%{"content" => answer([goal(2, "on", "Grid", "Turn on")])}))
        )

      assert {{:stop, :unbacked_goal, :leftover_clause, []}, _attempt} =
               plan("Turn on Grid and send the file to Jo.", route)
    end

    test "a control whose label an unseen control shares is refused, unless a section tells them apart" do
      twin = unseen("Grid", ["Ruler options"])

      route =
        route(
          :openrouter_qwen_4_35b,
          json(chat_body(%{"content" => answer([goal(2, "on", "Grid", "Turn on")])}))
        )

      assert {{:stop, :unbacked_goal, :same_name, about}, _attempt} =
               plan("Turn on Grid.", route, unseen: [twin])

      assert about == subject(2) ++ [Choice.subject(twin)]

      said = answer([goal(2, "on", "Grid in Layout", "Turn on")])
      route = route(:openrouter_qwen_4_35b, json(chat_body(%{"content" => said})))

      assert {{:ok, %Plan{goals: [%{id: 2, state: :on}]}}, _attempt} =
               plan("Turn on Grid in Layout.", route, unseen: [twin])
    end

    test "a malformed answer stops before input" do
      for text <- [
            "Grid on",
            Jason.encode!(%{goals: [], stop: "none", note: "x"}),
            Jason.encode!(%{
              goals: [%{id: "2", state: "on", control_words: "Grid", state_words: "on"}],
              stop: "none"
            }),
            Jason.encode!(%{
              goals: [%{id: 2, state: "maybe", control_words: "Grid", state_words: "on"}],
              stop: "none"
            }),
            Jason.encode!(%{goals: [%{id: 2, state: "on"}], stop: "none"}),
            answer([goal(2, "on", "Grid", "Turn on")], "ambiguous"),
            answer([], "later"),
            ""
          ] do
        route = route(:openrouter_qwen_4_35b, json(chat_body(%{"content" => text})))

        assert {{:stop, :planner_failed, :malformed_answer, []}, _attempt} =
                 plan("Turn on Grid.", route),
               inspect(text)
      end
    end

    test "content of any other shape is a provider error before input, and nothing raises" do
      for content <- [
            42,
            %{"text" => good_answer()},
            [%{"type" => "image_url", "image_url" => %{"url" => "https://example.test/a.png"}}],
            [%{"type" => "text", "text" => good_answer()}, %{"type" => "refusal"}]
          ] do
        route = route(:openrouter_qwen_4_35b, json(chat_body(%{"content" => content})))

        capture_log(fn ->
          assert {{:stop, :planner_failed, :provider_error, []}, %{usage: nil}} =
                   plan("Expand Layout, then turn on Grid.", route),
                 inspect(content)
        end)
      end
    end

    test "content sent as parts is read as its text parts, joined, and its reasoning is not" do
      {head, tail} = String.split_at(good_answer(), 20)

      parts = [
        %{"type" => "thinking", "thinking" => [%{"type" => "text", "text" => "Layout first."}]},
        %{"type" => "text", "text" => head},
        %{"type" => "text", "text" => tail}
      ]

      route = route(:mistral_5_flash, json(chat_body(%{"content" => parts})))

      assert {{:ok, %Plan{goals: [%{id: 1, state: :expanded}, %{id: 2, state: :on}]}}, _} =
               plan("Expand Layout, then turn on Grid.", route)
    end

    test "an adapter that exits before it answers stops the task, traced once, and nothing raises" do
      session = "voice_delegation_#{System.unique_integer([:positive])}"
      TelemetryCapture.attach([@call], session_id: session)
      route = route(:openrouter_qwen_4_35b, fn _conn -> exit(:vendor_gone) end)

      capture_log(fn ->
        assert {{:stop, :planner_failed, :crashed, []}, attempt} =
                 plan("Expand Layout, then turn on Grid.", route, session_id: session)

        assert %{usage: nil, answered_model: nil, words: nil} = attempt
      end)

      assert_receive {:telemetry, @call, _measurements, meta}
      refute_received {:telemetry, @call, _, _}
      assert %{status: :error, error_kind: :provider, agent: "window_planner"} = meta
      assert meta.content_withheld == true
      one_request()
    end

    test "an adapter that raises is crashed, logged by the exception's module alone, never its words" do
      session = "voice_delegation_#{System.unique_integer([:positive])}"
      TelemetryCapture.attach([@call], session_id: session)

      route =
        route(:openrouter_qwen_4_35b, fn _conn ->
          raise ArgumentError, "Ilsabet asked for plan 4417"
        end)

      log =
        capture_log(fn ->
          assert {{:stop, :planner_failed, :crashed, []}, %{usage: nil}} =
                   plan("Expand Layout, then turn on Grid.", route, session_id: session)
        end)

      assert log =~ "the adapter raised ArgumentError"
      refute log =~ "Ilsabet"
      assert_receive {:telemetry, @call, _measurements, %{status: :error, error_kind: :provider}}
      refute_received {:telemetry, @call, _, _}
      one_request()
    end

    test "a Chat Completions answer with no usage is a provider error, and nothing raises" do
      body = Map.delete(chat_body(%{"content" => good_answer()}), "usage")
      route = route(:openrouter_qwen_4_35b, json(body))

      capture_log(fn ->
        assert {{:stop, :planner_failed, :provider_error, []}, %{usage: nil}} =
                 plan("Expand Layout, then turn on Grid.", route)
      end)
    end

    test "a refusal stops before input and carries the vendor's own words" do
      route =
        route(
          :anthropic_haiku_5_5,
          json(
            anthropic_body("", %{
              "stop_reason" => "refusal",
              "content" => [],
              "stop_details" => %{
                "type" => "refusal",
                "category" => "cyber",
                "explanation" => "This request was declined by a safety classifier."
              }
            })
          )
        )

      assert {{:stop, :planner_failed, :refused, []}, attempt} = plan("Turn on Grid.", route)
      assert attempt.words == "This request was declined by a safety classifier."

      route =
        route(
          :openrouter_qwen_4_35b,
          json(chat_body(%{"content" => nil, "refusal" => "I can't help with that."}))
        )

      assert {{:stop, :planner_failed, :refused, []}, %{words: "I can't help with that."}} =
               plan("Turn on Grid.", route)
    end

    test "an unexpected tool call stops before input" do
      call = %{
        "id" => "call_1",
        "type" => "function",
        "function" => %{"name" => "set_control", "arguments" => ~s({"id":2})}
      }

      route =
        route(
          :openrouter_qwen_4_35b,
          json(chat_body(%{"content" => good_answer(), "tool_calls" => [call]}))
        )

      assert {{:stop, :planner_failed, :tool_call, []}, _attempt} = plan("Turn on Grid.", route)
    end

    test "an answer that spent the whole output budget is not read" do
      body = chat_body(%{"content" => good_answer()}, PlannerRequest.max_output_tokens())
      route = route(:openrouter_qwen_4_35b, json(body))

      assert {{:stop, :planner_failed, :output_budget, []}, attempt} =
               plan("Expand Layout, then turn on Grid.", route)

      assert attempt.usage.completion_tokens == 768
    end
  end

  describe "the budget" do
    test "the latency is the clock's, read around the whole call" do
      route = route(:openrouter_qwen_4_35b, json(chat_body(%{"content" => good_answer()})))

      assert {{:ok, %Plan{}}, %{latency_ms: 250}} =
               plan("Expand Layout, then turn on Grid.", route, clock: clock([1_000, 1_250]))
    end

    test "five seconds is one wall bound, connect included: a stalled connect is killed, and traced" do
      session = "voice_delegation_#{System.unique_integer([:positive])}"
      TelemetryCapture.attach([@call], session_id: session)
      route = route(:openrouter_qwen_4_35b, stalled_connect())

      # The deadline's wait, seen from the test: the request is stalled in the
      # task, and the five seconds pass with no reply.
      deadline = fn task, wait ->
        assert_receive {:stalled, stalled}
        send(self(), {:deadline, task.pid, stalled, wait})
        nil
      end

      assert {{:stop, :planner_failed, :timeout, []}, attempt} =
               plan("Turn on Grid.", route,
                 session_id: session,
                 yield_fn: deadline,
                 clock: clock([1_000, 6_000])
               )

      assert_received {:deadline, task, task, 5_000}
      refute Process.alive?(task)
      assert %{latency_ms: 5_000, usage: nil, answered_model: nil} = attempt

      assert_receive {:telemetry, @call, %{duration_ms: 5_000}, meta}
      refute_received {:telemetry, @call, _, _}
      assert %{status: :error, error_kind: :timeout, agent: "window_planner"} = meta
      assert meta.provider == :openrouter and meta.model == "qwen/qwen4-35b-a3b"
      assert meta.content_withheld == true
    end

    test "the call ends with the one who asked: no request outlives its caller" do
      test = self()
      route = route(:openrouter_qwen_4_35b, stalled_connect())

      wait = fn task, _wait ->
        send(test, {:task, task.pid})

        receive do
          :never -> nil
        after
          60_000 -> nil
        end
      end

      caller =
        Task.Supervisor.async_nolink(FermixCore.TaskSupervisor, fn ->
          plan("Turn on Grid.", route, yield_fn: wait)
        end)

      assert_receive {:task, task}
      assert_receive {:stalled, ^task}
      watched = WatchedProcess.monitor!(task)
      Process.exit(caller.pid, :kill)

      assert_receive {:DOWN, ^watched, :process, ^task, :owner_down}
    end

    test "a closed or refused connection is one request on every family, never sent again" do
      for entry <- [:anthropic_haiku_5_5, :openai_terra_6_1, :openrouter_qwen_4_35b],
          reason <- [:closed, :econnrefused] do
        route = route(entry, &Req.Test.transport_error(&1, reason))

        assert {{:stop, :planner_failed, :provider_error, []}, %{usage: nil}} =
                 plan("Turn on Grid.", route),
               inspect({entry, reason})

        one_request()
      end
    end

    test "a read that timed out is a timeout, and nothing is asked again" do
      route = route(:openrouter_qwen_4_35b, &Req.Test.transport_error(&1, :timeout))

      assert {{:stop, :planner_failed, :timeout, []}, %{usage: nil}} =
               plan("Turn on Grid.", route)

      one_request()
    end

    test "a provider error stops before input with the vendor's words, and is not retried" do
      words = "0 endpoints out of 2 requested are available matching your data policy"

      route =
        route(:openrouter_qwen_4_35b, fn conn ->
          conn
          |> Plug.Conn.put_status(404)
          |> Req.Test.json(%{"error" => %{"message" => words, "code" => 404}})
        end)

      assert {{:stop, :planner_failed, :provider_error, []}, attempt} =
               plan("Turn on Grid.", route)

      assert attempt.words =~ words
      one_request()

      route =
        route(:openrouter_qwen_4_35b, fn conn ->
          conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"error" => %{"message" => "busy"}})
        end)

      assert {{:stop, :planner_failed, :provider_error, []}, _attempt} =
               plan("Turn on Grid.", route)

      one_request()
    end

    test "more than 4 KiB of control data is refused intact, and nothing is sent" do
      long = String.duplicate("Show the full detail of every item ", 6)

      choices =
        for id <- 1..Choice.max_choices(), do: choice(id, "#{long}#{id}", :toggle, [])

      route = route(:openrouter_qwen_4_35b, json(chat_body(%{"content" => good_answer()})))

      assert byte_size(PlannerRequest.controls(choices)) > PlannerRequest.max_control_bytes()

      assert Planner.plan("Turn on Grid.", choices, [], route, correlation()) ==
               {{:stop, :too_much_control_data, nil, []}, nil}

      refute_received {:request, _body}
    end

    test "an instruction the matcher would not read is refused intact, and nothing is sent" do
      route = route(:openrouter_qwen_4_35b, json(chat_body(%{"content" => good_answer()})))

      assert plan(String.duplicate("Turn on Grid. ", 40), route) ==
               {{:stop, :too_long, nil, []}, nil}

      assert plan(<<0xFF, 0xFE>>, route) == {{:stop, :unsupported, :invalid_text, []}, nil}
      refute_received {:request, _body}
    end

    test "a question, a condition, a negation or a reference stops as the matcher stops, and nothing is sent" do
      route = route(:openrouter_qwen_4_35b, json(chat_body(%{"content" => good_answer()})))

      assert plan("Is Grid on?", route) == {{:stop, :ambiguous, :question, []}, nil}

      assert plan("Turn on Grid if Guides is off.", route) ==
               {{:stop, :unsupported, :condition, []}, nil}

      assert plan("Once Layout is open, turn on Grid.", route) ==
               {{:stop, :unsupported, :condition, []}, nil}

      assert plan("Don't turn on Grid.", route) == {{:stop, :ambiguous, :negation, []}, nil}
      assert plan("Turn on Grid, not Guides.", route) == {{:stop, :ambiguous, :negation, []}, nil}

      assert plan("Turn on everything other than Grid.", route) ==
               {{:stop, :ambiguous, :pronoun, []}, nil}

      assert plan("Turn on the one next to Grid.", route) ==
               {{:stop, :ambiguous, :pronoun, []}, nil}

      assert plan("Turn on Grid, that would be great.", route) ==
               {{:stop, :ambiguous, :pronoun, []}, nil}

      refute_received {:request, _body}
    end
  end

  describe "the request each family is sent" do
    test "binds the answer to the schema, caps it at 768 tokens, and sends no reasoning setting" do
      schema = PlannerRequest.schema() |> Jason.encode!() |> Jason.decode!()

      for entry <- [
            :anthropic_haiku_5_5,
            :openai_terra_6_1,
            :openrouter_haiku_5_5,
            :vercel_terra_6_1,
            :mistral_5_flash
          ] do
        plan("Expand Layout, then turn on Grid.", route(entry, json(good_body(entry))))
        body = one_request()

        assert body["model"] == PlannerModels.model(entry), inspect(entry)
        refute Map.has_key?(body, "tools"), inspect(entry)
        refute Map.has_key?(body, "reasoning"), inspect(entry)
        refute Map.has_key?(body, "reasoning_effort"), inspect(entry)
        refute Map.has_key?(body, "temperature"), inspect(entry)
        assert_family(entry, body, schema)
      end
    end
  end

  defp good_body(:anthropic_haiku_5_5), do: anthropic_body(good_answer())
  defp good_body(:openai_terra_6_1), do: responses_body(good_answer())
  defp good_body(_chat_completions), do: chat_body(%{"content" => good_answer()})

  defp assert_family(:anthropic_haiku_5_5, body, schema) do
    assert body["output_config"] == %{"format" => %{"type" => "json_schema", "schema" => schema}}
    assert body["max_tokens"] == 768
    # The explicit adaptive type is Haiku 5.5's own default, never a level.
    assert body["thinking"] in [nil, %{"type" => "adaptive"}]
  end

  defp assert_family(:openai_terra_6_1, body, schema) do
    assert body["text"] == %{
             "format" => %{
               "type" => "json_schema",
               "name" => "window_plan",
               "strict" => true,
               "schema" => schema
             }
           }

    assert body["max_output_tokens"] == 768
  end

  defp assert_family(_chat_completions, body, schema) do
    assert body["response_format"] == %{
             "type" => "json_schema",
             "json_schema" => %{"name" => "window_plan", "strict" => true, "schema" => schema}
           }

    assert body["max_tokens"] == 768
  end

  describe "the trace" do
    test "one provider call event, correlated to the delegation, with no content" do
      session = "voice_delegation_#{System.unique_integer([:positive])}"
      TelemetryCapture.attach([@call], session_id: session)
      route = route(:openrouter_qwen_4_35b, json(chat_body(%{"content" => good_answer()})))

      Planner.plan("Expand Layout, then turn on Grid.", window(), [], route,
        session_id: session,
        parent_session: "voice_live:3",
        yield_fn: &arrival/2
      )

      assert_receive {:telemetry, @call, %{duration_ms: _}, meta}
      refute_received {:telemetry, @call, _, _}

      assert meta.agent == Planner.agent()
      assert meta.parent_session == "voice_live:3"
      assert meta.provider == :openrouter
      assert meta.model == "qwen/qwen4-35b-a3b"
      assert meta.status == :ok
      assert meta.content_withheld == true
      assert meta.tokens.completion == 42

      shown = inspect(meta, limit: :infinity, printable_limit: :infinity)

      for secret <- ["Expand Layout", "Grid", "Guides", "Sidebar", "control_words", "sk-test"] do
        refute shown =~ secret, secret
      end
    end

    test "a call needs the delegation's session" do
      route = route(:openrouter_qwen_4_35b, json(chat_body(%{"content" => good_answer()})))

      assert_raise ArgumentError, fn -> Planner.plan("Turn on Grid.", window(), [], route, []) end
      refute_received {:request, _body}
    end
  end
end
