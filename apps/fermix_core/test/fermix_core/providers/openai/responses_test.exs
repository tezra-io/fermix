defmodule FermixCore.Providers.OpenAI.ResponsesTest do
  use ExUnit.Case, async: true

  alias FermixCore.Capabilities.Capability
  alias FermixCore.Providers.OpenAI.Responses

  defp capability do
    Capability.new(%{
      name: "echo",
      description: "Echo input back",
      parameters: %{type: "object", properties: %{text: %{type: "string"}}, required: ["text"]},
      kind: :builtin,
      executor: {Kernel, :inspect, []}
    })
  end

  defp text_response_body do
    %{
      "model" => "gpt-5.4-mini",
      "output" => [
        %{
          "type" => "message",
          "id" => "msg_1",
          "content" => [%{"type" => "output_text", "text" => "Hello user"}]
        }
      ],
      "usage" => %{"input_tokens" => 9, "output_tokens" => 3}
    }
  end

  defp function_call_response_body do
    %{
      "model" => "gpt-5.4-mini",
      "output" => [
        %{
          "type" => "function_call",
          "id" => "fc_1",
          "call_id" => "call_xyz",
          "name" => "echo",
          "arguments" => Jason.encode!(%{"text" => "yo"})
        }
      ],
      "usage" => %{"input_tokens" => 6, "output_tokens" => 4}
    }
  end

  defp missing_call_id_body do
    %{
      "model" => "gpt-5.4-mini",
      "output" => [
        %{
          "type" => "function_call",
          "id" => "fc_only",
          "name" => "echo",
          "arguments" => Jason.encode!(%{"text" => "yo"})
        }
      ],
      "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
    }
  end

  defp reasoning_response_body do
    %{
      "model" => "gpt-5.4-mini",
      "output" => [
        %{"type" => "reasoning", "id" => "rs_1", "encrypted_content" => "..."},
        %{
          "type" => "message",
          "id" => "msg_2",
          "content" => [%{"type" => "output_text", "text" => "thought it through"}]
        }
      ],
      "usage" => %{"input_tokens" => 4, "output_tokens" => 12}
    }
  end

  describe "to_provider_tools/1" do
    test "produces flat function shape with strict: false" do
      [tool] = Responses.to_provider_tools([capability()])

      assert tool.type == "function"
      assert tool.name == "echo"
      assert tool.description == "Echo input back"
      assert is_map(tool.parameters)
      assert tool.strict == false
    end

    test "returns [] for []" do
      assert Responses.to_provider_tools([]) == []
    end
  end

  describe "parse_response/1" do
    test "extracts text content from a message item" do
      turn = Responses.parse_response(text_response_body())

      assert turn.content == "Hello user"
      assert turn.tool_calls == []
      assert turn.usage.prompt_tokens == 9
      assert turn.usage.completion_tokens == 3
      assert turn.usage.total_tokens == 12
    end

    test "normalizes function_call items into atom-keyed maps" do
      turn = Responses.parse_response(function_call_response_body())

      assert [tc] = turn.tool_calls
      assert tc.id == "fc_1"
      assert tc.call_id == "call_xyz"
      assert tc.name == "echo"
      assert is_binary(tc.arguments)
    end

    test "falls back to a deterministic call_id when API omits it" do
      turn = Responses.parse_response(missing_call_id_body())

      assert [tc] = turn.tool_calls
      assert String.starts_with?(tc.call_id, "call_")
      assert byte_size(tc.call_id) == String.length("call_") + 12
    end

    test "preserves reasoning items in provider_state.output_items" do
      turn = Responses.parse_response(reasoning_response_body())

      types = Enum.map(turn.provider_state.output_items, & &1["type"])
      assert "reasoning" in types
      assert "message" in types
    end
  end

  describe "chat/3 — request shape and response handling" do
    test "emits provider telemetry with request shape" do
      test_pid = self()
      handler_id = "test-responses-request-shape-#{System.unique_integer()}"

      :telemetry.attach_many(
        handler_id,
        [[:fermix, :provider, :call], [:fermix, :provider, :tool_schema]],
        fn event, measurements, metadata, _config ->
          if self() == test_pid do
            send(test_pid, {:telemetry, event, measurements, metadata})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Req.Test.stub(__MODULE__, fn conn ->
        Req.Test.json(conn, text_response_body())
      end)

      assert {:ok, _turn} =
               Responses.chat(
                 [
                   %{role: "system", content: "You are helpful"},
                   %{role: "user", content: "Hi"}
                 ],
                 [capability()],
                 api_key: "sk-test",
                 model: "gpt-5.4-mini",
                 base_url: "https://api.openai.com/v1",
                 req_options: [plug: {Req.Test, __MODULE__}]
               )

      assert_receive {:telemetry, [:fermix, :provider, :call], measurements,
                      %{provider: :openai, adapter: :responses} = metadata}

      assert measurements.duration_ms >= 0
      assert metadata.input_items == 1
      assert metadata.input_bytes > 0
      assert metadata.instructions_bytes == byte_size("You are helpful")
      assert metadata.tools_count == 1
      assert metadata.tools_bytes > 0
      assert metadata.capabilities_count == 1

      assert_receive {:telemetry, [:fermix, :provider, :tool_schema], tool_measurements,
                      %{adapter: :responses_shared} = tool_metadata}

      assert tool_measurements.duration_us >= 0
      assert tool_measurements.tools_count == 1
      refute Map.has_key?(tool_measurements, :tools_bytes)
      assert tool_metadata.adapter == :responses_shared
    end

    test "posts item-list input with separate instructions and parses the response" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Jason.decode!(body)

        assert decoded["model"] == "gpt-5.4-mini"
        assert decoded["instructions"] == "You are helpful"
        assert decoded["store"] == false
        assert is_list(decoded["input"])
        assert hd(decoded["input"])["role"] == "user"

        Req.Test.json(conn, text_response_body())
      end)

      messages = [
        %{role: "system", content: "You are helpful"},
        %{role: "user", content: "Hi"}
      ]

      {:ok, turn} =
        Responses.chat(messages, [capability()],
          api_key: "sk-test",
          model: "gpt-5.4-mini",
          base_url: "https://api.openai.com/v1",
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      assert turn.content == "Hello user"
      assert turn.provider_state.tools != []
      assert turn.provider_state.capabilities == [capability()]
    end

    test "never sends temperature — the served reasoning models reject it" do
      # Every model this adapter serves (the gpt-5 catalog) 400s on a
      # `temperature` param ("Unsupported parameter"); a caller-supplied
      # temperature must be dropped, not forwarded. Caught live by the first
      # M22 eval box (run 29645334904).
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Jason.decode!(body)

        refute Map.has_key?(decoded, "temperature")

        Req.Test.json(conn, text_response_body())
      end)

      {:ok, _turn} =
        Responses.chat([%{role: "user", content: "Hi"}], [capability()],
          api_key: "sk-test",
          model: "gpt-5.6-luna",
          temperature: 0.7,
          base_url: "https://api.openai.com/v1",
          req_options: [plug: {Req.Test, __MODULE__}]
        )
    end

    test "returns an auth error when api_key is missing" do
      assert {:error, {:provider_error, %{provider: :openai, kind: :auth, message: message}}} =
               Responses.chat([%{role: "user", content: "x"}], [], model: "gpt-5.4-mini")

      assert message =~ "requires :api_key"
    end

    test "returns structured provider errors on a non-200 response" do
      Req.Test.stub(__MODULE__, fn conn ->
        Plug.Conn.send_resp(
          conn,
          429,
          Jason.encode!(%{
            error: %{
              code: "rate_limit_exceeded",
              message: "Too many requests"
            }
          })
        )
      end)

      {:error, {:provider_error, error}} =
        Responses.chat([%{role: "user", content: "x"}], [],
          api_key: "sk-test",
          model: "gpt-5.4-mini",
          base_url: "https://api.openai.com/v1",
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      assert error.provider == :openai
      assert error.adapter == :responses
      assert error.status == 429
      assert error.kind == :rate_limit
      assert error.code == "rate_limit_exceeded"
      assert error.message == "Too many requests"
    end

    test "error telemetry includes provider error details" do
      test_pid = self()
      telemetry_id = "responses-provider-error-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        telemetry_id,
        [:fermix, :provider, :call],
        fn event, measurements, metadata, _config ->
          if self() == test_pid do
            send(test_pid, {:telemetry, event, measurements, metadata})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(telemetry_id) end)

      Req.Test.stub(__MODULE__, fn conn ->
        Plug.Conn.send_resp(
          conn,
          503,
          Jason.encode!(%{"error" => %{"message" => "service overloaded"}})
        )
      end)

      {:error, {:provider_error, _error}} =
        Responses.chat([%{role: "user", content: "x"}], [],
          api_key: "sk-test",
          model: "gpt-5.4-mini",
          base_url: "https://api.openai.com/v1",
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      assert_receive {:telemetry, [:fermix, :provider, :call], measurements,
                      %{provider: :openai, adapter: :responses, error_status: 503} = metadata}

      assert measurements.duration_ms >= 0
      assert metadata.status == :error
      assert metadata.error_kind == :provider_unavailable
      assert metadata.error == "service overloaded"
    end

    test "provider telemetry includes the agent when supplied" do
      telemetry_id = "responses-provider-agent-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        telemetry_id,
        [:fermix, :provider, :call],
        fn event, measurements, metadata, test_pid ->
          if self() == test_pid do
            send(test_pid, {:telemetry, event, measurements, metadata})
          end
        end,
        self()
      )

      on_exit(fn -> :telemetry.detach(telemetry_id) end)

      Req.Test.stub(__MODULE__, fn conn ->
        Req.Test.json(conn, text_response_body())
      end)

      {:ok, _turn} =
        Responses.chat([%{role: "user", content: "x"}], [],
          agent: "main",
          api_key: "sk-test",
          model: "gpt-5.4-mini",
          base_url: "https://api.openai.com/v1",
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      # Pattern-filter on agent: the handler is attached to the global event,
      # so concurrently-running async tests emit provider calls (without
      # :agent) that would otherwise be received here first.
      assert_receive {:telemetry, [:fermix, :provider, :call], _measurements,
                      %{agent: "main"} = metadata}

      assert metadata.adapter == :responses
    end
  end

  describe "continue/3" do
    test "next input contains prior input + output items + function_call_outputs" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Jason.decode!(body)

        types = Enum.map(decoded["input"], &(&1["type"] || &1["role"]))
        assert "function_call" in types
        assert "function_call_output" in types
        assert "user" in types

        Req.Test.json(conn, text_response_body())
      end)

      provider_state = %{
        instructions: nil,
        input: [%{role: "user", content: [%{type: "input_text", text: "Hi"}]}],
        output_items: [
          %{
            "type" => "function_call",
            "id" => "fc_1",
            "call_id" => "call_xyz",
            "name" => "echo",
            "arguments" => "{}"
          }
        ],
        tools: [],
        capabilities: [capability()]
      }

      {:ok, turn} =
        Responses.continue(provider_state, [%{call_id: "call_xyz", output: "echoed"}],
          api_key: "sk-test",
          model: "gpt-5.4-mini",
          base_url: "https://api.openai.com/v1",
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      assert turn.content == "Hello user"
    end

    # With `store: false` nothing is kept server-side, so a step that omits
    # `instructions` runs without the system prompt.
    test "every step of the loop re-sends the instructions the turn started with" do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:request_body, Jason.decode!(body)})
        Req.Test.json(conn, function_call_response_body())
      end)

      opts = [
        api_key: "sk-test",
        model: "gpt-5.4-mini",
        base_url: "https://api.openai.com/v1",
        req_options: [plug: {Req.Test, __MODULE__}]
      ]

      messages = [
        %{role: "system", content: "You are helpful"},
        %{role: "user", content: "Hi"}
      ]

      {:ok, turn1} = Responses.chat(messages, [capability()], opts)

      {:ok, turn2} =
        Responses.continue(turn1.provider_state, [%{call_id: "call_xyz", output: "a"}], opts)

      {:ok, _turn3} =
        Responses.continue(turn2.provider_state, [%{call_id: "call_xyz", output: "b"}], opts)

      for _step <- 1..3 do
        assert_receive {:request_body, %{"instructions" => "You are helpful"}}
      end
    end

    # IN_LOOP_CONTEXT_OVERFLOW.md §3.3: the loop's `call_id => digest` map
    # rewrites replayed history only; this step's outputs are the loop's own.
    test "replayed function_call_outputs carry their substitution; this step's do not" do
      baseline = substitution_continue_input([])

      substituted =
        substitution_continue_input(
          tool_result_substitutions: %{"call_a" => "digest a", "call_new" => "digest new"}
        )

      # History, this step's function_call, its output: nothing added or dropped.
      assert length(substituted) == length(substitution_prior_input()) + 2
      assert substituted == List.update_at(baseline, 2, &Map.put(&1, "output", "digest a"))
      assert Enum.at(substituted, 4)["output"] == "raw b"

      assert List.last(substituted) == %{
               "type" => "function_call_output",
               "call_id" => "call_new",
               "output" => "fresh"
             }
    end

    test "an absent or empty substitution map leaves the replayed input as it is today" do
      baseline = substitution_continue_input([])
      prior = substitution_prior_input()

      assert substitution_continue_input(tool_result_substitutions: %{}) == baseline
      assert Enum.take(baseline, length(prior)) == prior |> Jason.encode!() |> Jason.decode!()
    end

    defp substitution_prior_input do
      [
        %{role: "user", content: [%{type: "input_text", text: "Hi"}]},
        %{
          "type" => "function_call",
          "call_id" => "call_a",
          "name" => "echo",
          "arguments" => "{}"
        },
        %{type: "function_call_output", call_id: "call_a", output: "raw a"},
        %{
          "type" => "function_call",
          "call_id" => "call_b",
          "name" => "echo",
          "arguments" => "{}"
        },
        %{type: "function_call_output", call_id: "call_b", output: "raw b"}
      ]
    end

    defp substitution_continue_input(extra_opts) do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:continue_input, Jason.decode!(body)["input"]})
        Req.Test.json(conn, text_response_body())
      end)

      provider_state = %{
        instructions: nil,
        input: substitution_prior_input(),
        output_items: [
          %{
            "type" => "function_call",
            "id" => "fc_new",
            "call_id" => "call_new",
            "name" => "echo",
            "arguments" => "{}"
          }
        ],
        tools: [],
        capabilities: [capability()]
      }

      opts =
        Keyword.merge(
          [
            api_key: "sk-test",
            model: "gpt-5.4-mini",
            base_url: "https://api.openai.com/v1",
            req_options: [plug: {Req.Test, __MODULE__}]
          ],
          extra_opts
        )

      {:ok, _turn} =
        Responses.continue(provider_state, [%{call_id: "call_new", output: "fresh"}], opts)

      assert_receive {:continue_input, input}
      input
    end
  end

  describe "supports_streaming?/0" do
    test "returns false" do
      refute Responses.supports_streaming?()
    end
  end

  describe "chat/3 — reasoning effort body shape" do
    test "omits the reasoning field when :reasoning_effort is nil" do
      decoded = capture_body(reasoning_effort: nil)
      refute Map.has_key?(decoded, "reasoning")
    end

    test "omits the reasoning field when :reasoning_effort is :none" do
      decoded = capture_body(reasoning_effort: :none)
      refute Map.has_key?(decoded, "reasoning")
    end

    test "sends reasoning: %{effort: <level>} for each supported non-:none level" do
      for level <- [:low, :medium, :high, :xhigh] do
        decoded = capture_body(reasoning_effort: level)
        assert decoded["reasoning"] == %{"effort" => Atom.to_string(level)}
      end
    end

    test "sends :max verbatim now that OpenAI accepts it (no longer clamped)" do
      decoded = capture_body(reasoning_effort: :max)
      assert decoded["reasoning"] == %{"effort" => "max"}
    end

    test "sends strict text.format schema when supplied" do
      decoded =
        capture_body(
          text_format: %{
            type: "json_schema",
            name: "memory_candidates",
            strict: true,
            schema: %{type: "object", required: ["candidates"]}
          }
        )

      assert decoded["text"]["format"]["type"] == "json_schema"
      assert decoded["text"]["format"]["strict"] == true
      assert decoded["text"]["format"]["schema"]["required"] == ["candidates"]
    end

    test "max_output_tokens caps the answer; without it nothing is capped" do
      assert capture_body(max_output_tokens: 768)["max_output_tokens"] == 768
      refute Map.has_key?(capture_body([]), "max_output_tokens")
    end

    test "raises ArgumentError for an invalid effort level" do
      assert_raise ArgumentError, ~r/invalid reasoning_effort: :weird/, fn ->
        Responses.chat([%{role: "user", content: "x"}], [],
          api_key: "sk-test",
          model: "gpt-5.4-mini",
          reasoning_effort: :weird,
          base_url: "https://api.openai.com/v1"
        )
      end
    end
  end

  describe "chat/3 — a refusal" do
    defp chat_answering(body) do
      stub = :"responses_refusal_#{System.unique_integer([:positive])}"
      Req.Test.stub(stub, fn conn -> Req.Test.json(conn, body) end)

      {:ok, turn} =
        Responses.chat([%{role: "user", content: "Hi"}], [],
          api_key: "sk-test",
          model: "gpt-6.1-terra",
          base_url: "https://api.openai.com/v1",
          req_options: [plug: {Req.Test, stub}]
        )

      turn
    end

    test "a refusal part keeps the vendor's own words on the turn" do
      turn =
        chat_answering(%{
          "model" => "gpt-6.1-terra",
          "output" => [
            %{
              "type" => "message",
              "id" => "msg_r",
              "content" => [%{"type" => "refusal", "refusal" => "I can't assist with that."}]
            }
          ],
          "usage" => %{"input_tokens" => 30, "output_tokens" => 7}
        })

      assert turn.refusal == "I can't assist with that."
      assert turn.content == ""
    end

    test "an answer carries no refusal" do
      refute Map.has_key?(chat_answering(text_response_body()), :refusal)
    end
  end

  # Fast mode (`service_tier: "fast"`) rides only when the route asks for it;
  # the call's trace names the speed OpenAI reports it ran at.
  describe "fast mode" do
    test "speed :fast sends service_tier fast" do
      assert capture_body(speed: :fast)["service_tier"] == "fast"
    end

    test "speed :standard and no speed send no service_tier" do
      refute Map.has_key?(capture_body(speed: :standard), "service_tier")
      refute Map.has_key?(capture_body([]), "service_tier")
    end

    test "a tool-loop step keeps asking for the fast tier" do
      test_id = :"responses_fast_continue_#{System.unique_integer([:positive])}"
      parent = self()

      Req.Test.stub(test_id, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(parent, {:captured_body, Jason.decode!(body)})
        Req.Test.json(conn, function_call_response_body())
      end)

      opts = [
        api_key: "sk-test",
        model: "gpt-6.2-sol",
        base_url: "https://api.openai.com/v1",
        speed: :fast,
        req_options: [plug: {Req.Test, test_id}]
      ]

      {:ok, turn} = Responses.chat([%{role: "user", content: "Hi"}], [capability()], opts)
      assert_receive {:captured_body, %{"service_tier" => "fast"}}

      results = [%{call_id: "call_xyz", output: "yo"}]
      {:ok, _turn} = Responses.continue(turn.provider_state, results, opts)
      assert_receive {:captured_body, %{"service_tier" => "fast"}}
    end

    for {reported, speed} <- [{"fast", "fast"}, {"priority", "fast"}, {"default", "standard"}] do
      test "the trace records #{speed} when OpenAI reports #{reported}" do
        assert fast_call_metadata(:fast, unquote(reported)).speed == unquote(speed)
      end
    end

    test "a route at standard speed records standard; a call without fast mode records none" do
      assert fast_call_metadata(:standard, "default").speed == "standard"
      refute Map.has_key?(fast_call_metadata(nil, "default"), :speed)
    end
  end

  defp fast_call_metadata(speed, reported_tier) do
    test_id = :"responses_fast_trace_#{System.unique_integer([:positive])}"
    session_id = "fast-#{System.unique_integer([:positive])}"

    FermixTestSupport.TelemetryCapture.attach([[:fermix, :provider, :call]],
      session_id: session_id
    )

    Req.Test.stub(test_id, fn conn ->
      Req.Test.json(conn, Map.put(text_response_body(), "service_tier", reported_tier))
    end)

    opts =
      [
        api_key: "sk-test",
        model: "gpt-6.2-sol",
        base_url: "https://api.openai.com/v1",
        session_id: session_id,
        req_options: [plug: {Req.Test, test_id}]
      ] ++ if(speed, do: [speed: speed], else: [])

    {:ok, _turn} = Responses.chat([%{role: "user", content: "Hi"}], [], opts)
    assert_receive {:telemetry, [:fermix, :provider, :call], _measurements, metadata}
    metadata
  end

  defp capture_body(opts) do
    test_id = :"responses_capture_#{System.unique_integer([:positive])}"
    parent = self()

    Req.Test.stub(test_id, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(parent, {:captured_body, Jason.decode!(body)})
      Req.Test.json(conn, %{"model" => "gpt-5", "output" => [], "usage" => %{}})
    end)

    {:ok, _turn} =
      Responses.chat(
        [%{role: "user", content: "Hi"}],
        [],
        Keyword.merge(
          [
            api_key: "sk-test",
            model: "gpt-5",
            base_url: "https://api.openai.com/v1",
            req_options: [plug: {Req.Test, test_id}]
          ],
          opts
        )
      )

    receive do
      {:captured_body, decoded} -> decoded
    after
      500 -> flunk("no body captured")
    end
  end

  # The parsed turn already carries `cached_input_tokens`; these prove the emit
  # site forwards it instead of rebuilding a two-key map, which is what decides
  # whether a span can be priced cache-aware or only at the ceiling.
  describe "chat/3 — cache-aware token telemetry" do
    test "the provider call event carries the cached count into the llm span" do
      metadata = cache_telemetry(%{"cached_tokens" => 6})

      assert metadata.tokens == %{prompt: 9, completion: 3, cached: 6}
    end

    test "a reported zero is kept, because the vendor measured it" do
      metadata = cache_telemetry(%{"cached_tokens" => 0})

      assert metadata.tokens == %{prompt: 9, completion: 3, cached: 0}
    end

    test "the cached key is absent when the vendor reported no cache detail" do
      metadata = cache_telemetry(nil)

      assert metadata.tokens == %{prompt: 9, completion: 3}
      refute Map.has_key?(metadata.tokens, :cached)
    end
  end

  defp cache_telemetry(details) do
    test_pid = self()
    handler_id = "test-openai-responses-cache-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:fermix, :provider, :call],
      fn event, measurements, metadata, _config ->
        if self() == test_pid, do: send(test_pid, {:telemetry, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, cached_response_body(details))
    end)

    assert {:ok, _turn} =
             Responses.chat(
               [%{role: "user", content: "hi"}],
               [],
               api_key: "sk-test",
               model: "gpt-5.4-mini",
               base_url: "https://api.openai.com/v1",
               req_options: [plug: {Req.Test, __MODULE__}]
             )

    assert_receive {:telemetry, [:fermix, :provider, :call], _measurements, metadata}
    metadata
  end

  defp cached_response_body(nil), do: text_response_body()

  defp cached_response_body(details) do
    body = text_response_body()
    put_in(body, ["usage", "input_tokens_details"], details)
  end
end
