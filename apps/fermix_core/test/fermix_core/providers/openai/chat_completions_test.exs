defmodule FermixCore.Providers.OpenAI.ChatCompletionsTest do
  use ExUnit.Case, async: true

  alias FermixCore.Capabilities.Capability
  alias FermixCore.Providers.OpenAI.ChatCompletions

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
      "choices" => [
        %{
          "message" => %{"role" => "assistant", "content" => "Hi there"},
          "model" => "gpt-5.4-mini"
        }
      ],
      "usage" => %{"prompt_tokens" => 5, "completion_tokens" => 3, "total_tokens" => 8}
    }
  end

  defp tool_call_response_body do
    %{
      "model" => "gpt-5.4-mini",
      "choices" => [
        %{
          "message" => %{
            "role" => "assistant",
            "content" => nil,
            "tool_calls" => [
              %{
                "id" => "call_abc",
                "type" => "function",
                "function" => %{
                  "name" => "echo",
                  "arguments" => Jason.encode!(%{"text" => "hello"})
                }
              }
            ]
          },
          "model" => "gpt-5.4-mini"
        }
      ],
      "usage" => %{"prompt_tokens" => 7, "completion_tokens" => 4, "total_tokens" => 11}
    }
  end

  describe "to_provider_tools/1" do
    test "wraps each capability in {type: function, function: {...}}" do
      [tool] = ChatCompletions.to_provider_tools([capability()])

      assert tool.type == "function"
      assert tool.function.name == "echo"
      assert tool.function.description == "Echo input back"
      assert is_map(tool.function.parameters)
    end

    test "returns [] when given []" do
      assert ChatCompletions.to_provider_tools([]) == []
    end
  end

  describe "parse_response/1" do
    test "builds a normalized turn from a text-only response" do
      turn = ChatCompletions.parse_response(text_response_body())

      assert turn.content == "Hi there"
      assert turn.tool_calls == []
      assert turn.usage.prompt_tokens == 5
      assert turn.usage.completion_tokens == 3
      assert turn.usage.total_tokens == 8
      assert turn.model == "gpt-5.4-mini"
    end

    test "normalizes tool calls into atom-keyed maps" do
      turn = ChatCompletions.parse_response(tool_call_response_body())

      assert [tool_call] = turn.tool_calls
      assert tool_call.id == "call_abc"
      assert tool_call.call_id == "call_abc"
      assert tool_call.name == "echo"
      assert is_binary(tool_call.arguments)
    end
  end

  describe "parse_tool_calls/1" do
    test "extracts and normalizes tool_calls when present" do
      [tool_call] = ChatCompletions.parse_tool_calls(tool_call_response_body())
      assert tool_call.name == "echo"
      assert tool_call.call_id == "call_abc"
    end

    test "returns [] for text-only responses" do
      assert ChatCompletions.parse_tool_calls(text_response_body()) == []
    end
  end

  describe "chat/3 — request shape and response handling" do
    test "a user message with parts becomes a multimodal content array" do
      png = <<137, 80, 78, 71>>

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Jason.decode!(body)

        assert [%{"role" => "user", "content" => [text_part, image_part]}] = decoded["messages"]
        assert text_part == %{"type" => "text", "text" => "what is this?"}
        assert image_part["type"] == "image_url"
        assert image_part["image_url"]["url"] == "data:image/png;base64," <> Base.encode64(png)

        Req.Test.json(conn, text_response_body())
      end)

      messages = [
        %{
          role: "user",
          content: "what is this?",
          parts: [%{type: :image, mime_type: "image/png", data: png}]
        }
      ]

      assert {:ok, _turn} =
               ChatCompletions.chat(messages, [],
                 api_key: "sk-test",
                 provider: :openai,
                 model: "gpt-5.4-mini",
                 base_url: "https://api.openai.com/v1",
                 req_options: [plug: {Req.Test, __MODULE__}]
               )
    end

    test "a PDF part becomes a file part with its name and a base64 data URL (M67)" do
      pdf = "%PDF-1.4 lease 7731"

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Jason.decode!(body)

        assert [%{"role" => "user", "content" => [_text_part, file_part]}] = decoded["messages"]

        assert file_part == %{
                 "type" => "file",
                 "file" => %{
                   "filename" => "lease.pdf",
                   "file_data" => "data:application/pdf;base64," <> Base.encode64(pdf)
                 }
               }

        refute Map.has_key?(decoded, "plugins")
        Req.Test.json(conn, text_response_body())
      end)

      assert {:ok, _turn} =
               ChatCompletions.chat(pdf_messages(pdf), [],
                 api_key: "sk-test",
                 provider: :venice,
                 model: "venice-test",
                 base_url: "https://venice.test/api/v1",
                 req_options: [plug: {Req.Test, __MODULE__}]
               )
    end

    test "OpenRouter pins the model's own PDF reading only when a PDF rides (no paid OCR)" do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:plugins, Map.get(Jason.decode!(body), "plugins")})
        Req.Test.json(conn, text_response_body())
      end)

      opts = [
        api_key: "sk-test",
        provider: :openrouter,
        model: "anthropic/claude-test",
        base_url: "https://openrouter.test/api/v1",
        req_options: [plug: {Req.Test, __MODULE__}]
      ]

      assert {:ok, _turn} = ChatCompletions.chat(pdf_messages("%PDF-1.4"), [], opts)
      assert_receive {:plugins, [%{"id" => "file-parser", "pdf" => %{"engine" => "native"}}]}

      assert {:ok, _turn} = ChatCompletions.chat([%{role: "user", content: "hi"}], [], opts)
      assert_receive {:plugins, nil}
    end

    test "posts the standard chat completions body and parses the response" do
      test_pid = self()
      handler_id = "test-chat-completions-tool-schema-#{System.unique_integer()}"

      :telemetry.attach(
        handler_id,
        [:fermix, :provider, :tool_schema],
        fn event, measurements, metadata, _config ->
          if self() == test_pid do
            send(test_pid, {:telemetry, event, measurements, metadata})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      response_format = %{
        type: "json_schema",
        json_schema: %{
          name: "memory_candidates",
          strict: true,
          schema: %{type: "object", required: ["candidates"]}
        }
      }

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Jason.decode!(body)

        assert decoded["model"] == "gpt-5.4-mini"
        assert decoded["temperature"] == 0.4
        assert is_list(decoded["messages"])
        assert is_list(decoded["tools"])
        assert hd(decoded["tools"])["type"] == "function"
        assert hd(decoded["tools"])["function"]["name"] == "echo"
        assert decoded["response_format"]["json_schema"]["strict"] == true

        Req.Test.json(conn, text_response_body())
      end)

      messages = [%{role: "user", content: "Hi"}]

      {:ok, turn} =
        ChatCompletions.chat(messages, [capability()],
          api_key: "sk-test",
          provider: :openai,
          model: "gpt-5.4-mini",
          temperature: 0.4,
          response_format: response_format,
          base_url: "https://api.openai.com/v1",
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      assert turn.content == "Hi there"
      assert turn.provider_state.messages == messages
      assert turn.provider_state.assistant.role == "assistant"
      assert turn.provider_state.capabilities == [capability()]

      assert_receive {:telemetry, [:fermix, :provider, :tool_schema], measurements,
                      %{adapter: :chat_completions} = metadata}

      assert measurements.duration_us >= 0
      assert measurements.tools_count == 1
      refute Map.has_key?(measurements, :tools_bytes)
      assert measurements.capabilities_count == 1
      assert metadata.adapter == :chat_completions
    end

    test "sends reasoning_effort on the wire and reports it on the call telemetry" do
      handler_id = "cc-effort-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        handler_id,
        [:fermix, :provider, :call],
        fn _event, _measurements, metadata, _config ->
          if self() == test_pid do
            send(test_pid, {:telemetry_call, metadata})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(body)["reasoning_effort"] == "high"
        Req.Test.json(conn, text_response_body())
      end)

      {:ok, _turn} =
        ChatCompletions.chat([%{role: "user", content: "hi"}], [],
          api_key: "sk-test",
          provider: :openai,
          model: "o4-custom",
          base_url: "https://api.openai.com/v1",
          reasoning_effort: :high,
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      assert_receive {:telemetry_call, %{provider: :openai, reasoning_effort: :high}}
    end

    test "omits reasoning_effort from the body and telemetry when unset (effort-less providers)" do
      handler_id = "cc-effort-absent-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        handler_id,
        [:fermix, :provider, :call],
        fn _event, _measurements, metadata, _config ->
          if self() == test_pid do
            send(test_pid, {:telemetry_call, metadata})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        refute Map.has_key?(Jason.decode!(body), "reasoning_effort")
        Req.Test.json(conn, text_response_body())
      end)

      {:ok, _turn} =
        ChatCompletions.chat([%{role: "user", content: "hi"}], [],
          api_key: "sk-or-test",
          provider: :openrouter,
          model: "anthropic/claude-sonnet-4.6",
          base_url: "https://openrouter.test/api/v1",
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      assert_receive {:telemetry_call, %{provider: :openrouter, reasoning_effort: nil}}
    end

    test "returns an auth error when api_key is missing" do
      assert {:error, {:provider_error, %{provider: :openai, kind: :auth, message: message}}} =
               ChatCompletions.chat([], [], model: "gpt-5.4-mini", provider: :openai)

      assert message =~ "requires :api_key"
    end

    test "keyless auth (:none) sends no authorization header and needs no key" do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(test_pid, {:auth_header, Plug.Conn.get_req_header(conn, "authorization")})

        Req.Test.json(conn, %{
          "choices" => [%{"message" => %{"content" => "local ok"}}],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
        })
      end)

      assert {:ok, turn} =
               ChatCompletions.chat(
                 [%{role: "user", content: "hi"}],
                 [],
                 model: "qwen3:32b",
                 provider: :ollama,
                 auth: :none,
                 base_url: "http://localhost:11434/v1",
                 req_options: [plug: {Req.Test, __MODULE__}]
               )

      assert turn.content == "local ok"
      assert_receive {:auth_header, []}
    end

    test "sends the attribution headers only for :openrouter and :vercel" do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(
          test_pid,
          {:headers, Plug.Conn.get_req_header(conn, "http-referer"),
           Plug.Conn.get_req_header(conn, "x-title")}
        )

        Req.Test.json(conn, %{
          "choices" => [%{"message" => %{"content" => "ok"}}],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
        })
      end)

      base_opts = [
        model: "anthropic/claude-sonnet-4.6",
        api_key: "sk-or-test",
        base_url: "https://openrouter.test/api/v1",
        req_options: [plug: {Req.Test, __MODULE__}]
      ]

      {:ok, _turn} =
        ChatCompletions.chat(
          [%{role: "user", content: "hi"}],
          [],
          Keyword.put(base_opts, :provider, :openrouter)
        )

      assert_receive {:headers, ["https://fermix.sh"], ["Fermix"]}

      # M105 §9 D3: the gateway reads the same two app-attribution headers.
      {:ok, _turn} =
        ChatCompletions.chat(
          [%{role: "user", content: "hi"}],
          [],
          Keyword.put(base_opts, :provider, :vercel)
        )

      assert_receive {:headers, ["https://fermix.sh"], ["Fermix"]}

      {:ok, _turn} =
        ChatCompletions.chat(
          [%{role: "user", content: "hi"}],
          [],
          Keyword.put(base_opts, :provider, :openai)
        )

      assert_receive {:headers, [], []}
    end

    # M49 §3.2: Venice prepends its own system prompt unless told not to, and
    # returns reasoning inline in `content` unless told to strip it — and this
    # adapter reads `content` only. Both are constants on every Venice request
    # and must appear on no other provider's.
    test "sends venice_parameters only for :venice" do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:body, Jason.decode!(raw)})

        Req.Test.json(conn, %{
          "choices" => [%{"message" => %{"content" => "ok"}}],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
        })
      end)

      base_opts = [
        model: "grok-4-6",
        api_key: "vk-test",
        base_url: "https://api.venice.test/api/v1",
        req_options: [plug: {Req.Test, __MODULE__}]
      ]

      {:ok, _turn} =
        ChatCompletions.chat(
          [%{role: "user", content: "hi"}],
          [],
          Keyword.put(base_opts, :provider, :venice)
        )

      assert_receive {:body, venice_body}

      assert venice_body["venice_parameters"] == %{
               "include_venice_system_prompt" => false,
               "strip_thinking_response" => true
             }

      for provider <- [:openai, :openrouter, :mistral, :vercel, :ollama] do
        {:ok, _turn} =
          ChatCompletions.chat(
            [%{role: "user", content: "hi"}],
            [],
            Keyword.put(base_opts, :provider, provider)
          )

        assert_receive {:body, other_body}
        refute Map.has_key?(other_body, "venice_parameters"), "#{provider} sent venice_parameters"
      end
    end

    # The continuation builds its own request, so a constant that rode only the
    # first call would drop Fermix's prompt from every turn after the first.
    test "continue/3 sends venice_parameters too" do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:body, Jason.decode!(raw)})

        Req.Test.json(conn, %{
          "choices" => [%{"message" => %{"content" => "done"}}],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
        })
      end)

      state = %{
        messages: [%{role: "user", content: "hi"}],
        assistant: %{role: "assistant", content: ""},
        capabilities: []
      }

      {:ok, _turn} =
        ChatCompletions.continue(
          state,
          [%{call_id: "call-1", output: "42"}],
          model: "grok-4-6",
          api_key: "vk-test",
          provider: :venice,
          base_url: "https://api.venice.test/api/v1",
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      assert_receive {:body, body}
      assert body["venice_parameters"]["include_venice_system_prompt"] == false
      assert body["venice_parameters"]["strip_thinking_response"] == true
    end

    # M105 §3.2: the gateway places prompt-cache markers itself only when asked,
    # and by Vercel's documentation nothing on Anthropic's models is cached
    # without them. A constant on every Vercel request, on no other provider's,
    # and nothing else changes: temperature
    # rides as it does everywhere and no reasoning field is sent.
    test "sends providerOptions.gateway.caching only for :vercel" do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:body, Jason.decode!(raw)})

        Req.Test.json(conn, %{
          "choices" => [%{"message" => %{"content" => "ok"}}],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
        })
      end)

      base_opts = [
        model: "anthropic/claude-sonnet-4.6",
        api_key: "vck-test",
        base_url: "https://ai-gateway.vercel.test/v1",
        req_options: [plug: {Req.Test, __MODULE__}]
      ]

      {:ok, _turn} =
        ChatCompletions.chat(
          [%{role: "user", content: "hi"}],
          [],
          Keyword.put(base_opts, :provider, :vercel)
        )

      assert_receive {:body, vercel_body}
      assert vercel_body["providerOptions"] == %{"gateway" => %{"caching" => "auto"}}
      assert vercel_body["temperature"] == 0.7
      refute Map.has_key?(vercel_body, "reasoning")
      refute Map.has_key?(vercel_body, "reasoning_effort")
      refute Map.has_key?(vercel_body, "venice_parameters")

      for provider <- [:openai, :openrouter, :mistral, :venice, :ollama] do
        {:ok, _turn} =
          ChatCompletions.chat(
            [%{role: "user", content: "hi"}],
            [],
            Keyword.put(base_opts, :provider, provider)
          )

        assert_receive {:body, other_body}
        refute Map.has_key?(other_body, "providerOptions"), "#{provider} sent providerOptions"
      end
    end

    # The continuation builds its own request, so caching asked for on the
    # first call alone would leave every later turn of a tool loop uncached.
    test "continue/3 sends providerOptions.gateway.caching too" do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:body, Jason.decode!(raw)})

        Req.Test.json(conn, %{
          "choices" => [%{"message" => %{"content" => "done"}}],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
        })
      end)

      state = %{
        messages: [%{role: "user", content: "hi"}],
        assistant: %{role: "assistant", content: ""},
        capabilities: []
      }

      {:ok, _turn} =
        ChatCompletions.continue(
          state,
          [%{call_id: "call-1", output: "42"}],
          model: "anthropic/claude-sonnet-4.6",
          api_key: "vck-test",
          provider: :vercel,
          base_url: "https://ai-gateway.vercel.test/v1",
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      assert_receive {:body, body}
      assert body["providerOptions"] == %{"gateway" => %{"caching" => "auto"}}
    end

    # OpenRouter caches a prompt on Anthropic's models only when asked. Measured
    # on a Claude tool loop: no later step read the cache without the marker and
    # every one did with it; a model that caches by itself read as before.
    test "sends a request-root cache_control only for :openrouter" do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:body, Jason.decode!(raw)})

        Req.Test.json(conn, %{
          "choices" => [%{"message" => %{"content" => "ok"}}],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
        })
      end)

      base_opts = [
        model: "anthropic/claude-sonnet-4.6",
        api_key: "sk-or-test",
        base_url: "https://openrouter.test/api/v1",
        req_options: [plug: {Req.Test, __MODULE__}]
      ]

      {:ok, _turn} =
        ChatCompletions.chat(
          [%{role: "user", content: "hi"}],
          [],
          Keyword.put(base_opts, :provider, :openrouter)
        )

      assert_receive {:body, openrouter_body}
      assert openrouter_body["cache_control"] == %{"type" => "ephemeral"}
      assert openrouter_body["temperature"] == 0.7

      for provider <- [:openai, :mistral, :venice, :vercel, :ollama] do
        {:ok, _turn} =
          ChatCompletions.chat(
            [%{role: "user", content: "hi"}],
            [],
            Keyword.put(base_opts, :provider, provider)
          )

        assert_receive {:body, other_body}
        refute Map.has_key?(other_body, "cache_control"), "#{provider} sent cache_control"
      end
    end

    # Both routers serve one model from several hosts, and a request reads only
    # the cache of the host it lands on. Each takes a name for the conversation
    # and keeps its requests together: OpenRouter as `session_id`, Venice as
    # `prompt_cache_key`. The continuation builds its own request, so it names
    # the conversation too.
    test "the conversation the caller names rides under each router's own name for it" do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:body, Jason.decode!(raw)})

        Req.Test.json(conn, %{
          "choices" => [%{"message" => %{"content" => "ok"}}],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
        })
      end)

      state = %{
        messages: [%{role: "user", content: "hi"}],
        assistant: %{role: "assistant", content: ""},
        capabilities: []
      }

      opts = fn provider ->
        [
          model: "invented-model",
          api_key: "test-key",
          provider: provider,
          base_url: "https://router.test/v1",
          conversation_ref: "0c1d2e3f4a5b6c7d8e9f0a1b2c3d4e5f",
          req_options: [plug: {Req.Test, __MODULE__}]
        ]
      end

      for {provider, field, absent} <- [
            {:openrouter, "session_id", "prompt_cache_key"},
            {:venice, "prompt_cache_key", "session_id"}
          ] do
        {:ok, _turn} =
          ChatCompletions.chat([%{role: "user", content: "hi"}], [], opts.(provider))

        assert_receive {:body, first}
        assert first[field] == "0c1d2e3f4a5b6c7d8e9f0a1b2c3d4e5f"
        refute Map.has_key?(first, absent)

        {:ok, _turn} =
          ChatCompletions.continue(state, [%{call_id: "call-1", output: "42"}], opts.(provider))

        assert_receive {:body, later}
        assert later[field] == "0c1d2e3f4a5b6c7d8e9f0a1b2c3d4e5f"
      end

      for provider <- [:openai, :mistral, :vercel, :ollama] do
        {:ok, _turn} =
          ChatCompletions.chat([%{role: "user", content: "hi"}], [], opts.(provider))

        assert_receive {:body, other}
        refute Map.has_key?(other, "session_id"), "#{provider} sent session_id"
        refute Map.has_key?(other, "prompt_cache_key"), "#{provider} sent prompt_cache_key"
      end
    end

    test "a call that names no conversation sends no name for one" do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:body, Jason.decode!(raw)})

        Req.Test.json(conn, %{
          "choices" => [%{"message" => %{"content" => "ok"}}],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
        })
      end)

      for provider <- [:openrouter, :venice] do
        {:ok, _turn} =
          ChatCompletions.chat(
            [%{role: "user", content: "hi"}],
            [],
            model: "invented-model",
            api_key: "test-key",
            provider: provider,
            base_url: "https://router.test/v1",
            req_options: [plug: {Req.Test, __MODULE__}]
          )

        assert_receive {:body, body}
        refute Map.has_key?(body, "session_id")
        refute Map.has_key?(body, "prompt_cache_key")
      end
    end

    # M12 §2.3-5: the adapter serves several providers; attribution must
    # come from the resolver, never default to :openai.
    test "raises when the :provider opt is missing" do
      assert_raise ArgumentError, ~r/requires a :provider atom/, fn ->
        ChatCompletions.chat([], [], model: "gpt-5.4-mini", api_key: "sk-test")
      end
    end

    test "attributes errors and telemetry to the resolver-supplied provider" do
      handler_id = "cc-provider-attribution-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        handler_id,
        [:fermix, :provider, :call],
        fn _event, _measurements, metadata, _config ->
          if self() == test_pid do
            send(test_pid, {:telemetry_call, metadata})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Req.Test.stub(__MODULE__, fn conn ->
        Plug.Conn.send_resp(conn, 429, Jason.encode!(%{error: %{message: "slow down"}}))
      end)

      assert {:error, {:provider_error, %{provider: :openrouter, kind: :rate_limit}}} =
               ChatCompletions.chat(
                 [%{role: "user", content: "hi"}],
                 [],
                 model: "anthropic/claude-sonnet-4.6",
                 api_key: "sk-or-test",
                 provider: :openrouter,
                 base_url: "https://openrouter.test/api/v1",
                 req_options: [plug: {Req.Test, __MODULE__}]
               )

      # Telemetry handlers are global: filter on provider so concurrently
      # running async tests' events don't cross-match (playbook note 30).
      assert_receive {:telemetry_call, %{provider: :openrouter} = metadata}
      assert metadata.adapter == :chat_completions
    end

    test "returns structured provider errors on a non-200 response" do
      Req.Test.stub(__MODULE__, fn conn ->
        Plug.Conn.send_resp(
          conn,
          401,
          Jason.encode!(%{error: %{code: "invalid_api_key", message: "bad key"}})
        )
      end)

      {:error, {:provider_error, error}} =
        ChatCompletions.chat([%{role: "user", content: "x"}], [],
          api_key: "sk-test",
          provider: :openai,
          model: "gpt-5.4-mini",
          base_url: "https://api.openai.com/v1",
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      assert error.provider == :openai
      assert error.adapter == :chat_completions
      assert error.status == 401
      assert error.kind == :auth
      assert error.code == "invalid_api_key"
      assert error.message == "bad key"
    end

    test "error telemetry includes provider error details" do
      test_pid = self()
      telemetry_id = "chat-completions-provider-error-#{System.unique_integer([:positive])}"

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
          429,
          Jason.encode!(%{error: %{code: "insufficient_quota", message: "quota exhausted"}})
        )
      end)

      {:error, {:provider_error, _error}} =
        ChatCompletions.chat([%{role: "user", content: "x"}], [],
          api_key: "sk-test",
          provider: :openai,
          model: "gpt-5.4-mini",
          base_url: "https://api.openai.com/v1",
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      assert_receive {:telemetry, [:fermix, :provider, :call], measurements,
                      %{adapter: :chat_completions, error_status: 429} = metadata}

      assert measurements.duration_ms >= 0
      assert metadata.status == :error
      assert metadata.error_kind == :quota
      assert metadata.error_code == "insufficient_quota"
      assert metadata.error == "quota exhausted"
    end
  end

  # IN_LOOP_CONTEXT_OVERFLOW.md §3.3: OpenRouter, Ollama, Venice and Hugging
  # Face routes ride this adapter, so it has to name an overflow the way the
  # Responses surfaces do for the loop's recovery to fire on every route.
  describe "chat/3 — an output cap, no sampling setting and a refusal" do
    defp captured_chat(opts, response \\ nil) do
      parent = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(parent, {:captured_body, Jason.decode!(body)})
        Req.Test.json(conn, response || text_response_body())
      end)

      {:ok, turn} =
        ChatCompletions.chat(
          [%{role: "user", content: "Hi"}],
          [],
          Keyword.merge(
            [
              api_key: "sk-test",
              provider: :openrouter,
              model: "qwen/qwen4-35b-a3b",
              base_url: "https://openrouter.ai/api/v1",
              req_options: [plug: {Req.Test, __MODULE__}]
            ],
            opts
          )
        )

      assert_receive {:captured_body, body}
      {body, turn}
    end

    test "max_output_tokens caps the answer as max_tokens; without it nothing is capped" do
      {capped, _turn} = captured_chat(max_output_tokens: 768)
      assert capped["max_tokens"] == 768

      {plain, _turn} = captured_chat([])
      refute Map.has_key?(plain, "max_tokens")
    end

    test "temperature: nil sends no temperature; without the opt the default stays" do
      {none, _turn} = captured_chat(temperature: nil)
      refute Map.has_key?(none, "temperature")

      {default, _turn} = captured_chat([])
      assert default["temperature"] == 0.7
    end

    test "a refusal keeps the vendor's own words on the turn" do
      refused = %{
        "model" => "qwen/qwen4-35b-a3b",
        "choices" => [
          %{
            "message" => %{
              "role" => "assistant",
              "content" => nil,
              "refusal" => "I can't help with that request."
            }
          }
        ],
        "usage" => %{"prompt_tokens" => 30, "completion_tokens" => 6, "total_tokens" => 36}
      }

      {_body, turn} = captured_chat([], refused)
      assert turn.refusal == "I can't help with that request."
      assert turn.content == ""

      {_body, answered} = captured_chat([])
      refute Map.has_key?(answered, :refusal)
    end
  end

  describe "chat/3 — an answer with no usage" do
    test "is the unexpected-response error, logged with its body, and nothing raises" do
      body = Map.delete(text_response_body(), "usage")
      Req.Test.stub(__MODULE__, &Req.Test.json(&1, body))

      {result, log} =
        ExUnit.CaptureLog.with_log(fn ->
          ChatCompletions.chat([%{role: "user", content: "Hi"}], [],
            api_key: "sk-test",
            provider: :openrouter,
            model: "qwen/qwen4-35b-a3b",
            base_url: "https://openrouter.ai/api/v1",
            agent: "main",
            req_options: [plug: {Req.Test, __MODULE__}]
          )
        end)

      assert result == {:error, "Unexpected response format"}
      assert log =~ "Unexpected openrouter Chat Completions response: 200 -"
      assert log =~ "Hi there"
    end
  end

  describe "chat/3 — content sent as a list of parts" do
    defp parts_chat(content) do
      body =
        put_in(text_response_body(), ["choices", Access.at(0), "message", "content"], content)

      Req.Test.stub(__MODULE__, &Req.Test.json(&1, body))

      ChatCompletions.chat([%{role: "user", content: "Hi"}], [],
        api_key: "sk-test",
        provider: :mistral,
        model: "mistral-5-flash",
        base_url: "https://api.mistral.ai/v1",
        agent: "main",
        req_options: [plug: {Req.Test, __MODULE__}]
      )
    end

    test "the answer is the text parts, joined; reasoning and citation markers are no part of it" do
      content = [
        %{
          "type" => "thinking",
          "thinking" => [%{"type" => "text", "text" => "The owner greets me back."}]
        },
        %{"type" => "text", "text" => "Hi "},
        %{"type" => "reference", "reference_ids" => [0]},
        %{"type" => "text", "text" => "there"}
      ]

      assert {:ok, turn} = parts_chat(content)
      assert turn.content == "Hi there"
      assert {:ok, %{content: ""}} = parts_chat([])
    end

    test "a part of any other kind is the unexpected-response error, logged, and nothing raises" do
      for content <- [
            [%{"type" => "text", "text" => "Hi"}, %{"type" => "image_url", "image_url" => %{}}],
            [%{"type" => "text", "text" => 42}],
            42
          ] do
        {result, log} = ExUnit.CaptureLog.with_log(fn -> parts_chat(content) end)

        assert result == {:error, "Unexpected response format"}, inspect(content)
        assert log =~ "Unexpected mistral Chat Completions response: 200 -"
      end
    end
  end

  describe "chat/3 — context overflow" do
    defp overflow_chat(respond) do
      Req.Test.stub(__MODULE__, respond)

      ChatCompletions.chat([%{role: "user", content: "x"}], [],
        api_key: "sk-test",
        provider: :openrouter,
        model: "anthropic/claude-sonnet-4.6",
        base_url: "https://openrouter.ai/api/v1",
        req_options: [plug: {Req.Test, __MODULE__}]
      )
    end

    test "a context_length_exceeded error code returns bare :context_length_exceeded" do
      body = %{
        "error" => %{"code" => "context_length_exceeded", "message" => "Input is too long."}
      }

      assert {:error, :context_length_exceeded} =
               overflow_chat(fn conn ->
                 conn |> Plug.Conn.put_status(400) |> Req.Test.json(body)
               end)
    end

    test "a 400 whose message names the maximum context length returns the same" do
      body = %{
        "error" => %{
          "message" =>
            "This model's maximum context length is 128000 tokens. " <>
              "However, you requested 190000 tokens."
        }
      }

      assert {:error, :context_length_exceeded} =
               overflow_chat(fn conn -> Plug.Conn.send_resp(conn, 400, Jason.encode!(body)) end)
    end

    test "an unrelated 400 stays a structured provider error" do
      body = %{
        "error" => %{"code" => "invalid_request_error", "message" => "tools[0] is malformed"}
      }

      assert {:error, {:provider_error, error}} =
               overflow_chat(fn conn ->
                 conn |> Plug.Conn.put_status(400) |> Req.Test.json(body)
               end)

      assert error.provider == :openrouter
      assert error.adapter == :chat_completions
      assert error.status == 400
      assert error.code == "invalid_request_error"
      assert error.message == "tools[0] is malformed"
    end

    # Vercel AI Gateway tries a model on several upstream providers, and `error`
    # carries the last attempt's words. Cut from the live answer to a prompt
    # over Grok 4.7's window (M105 §11.8): Vertex, tried last, said only "Bad
    # Request"; xAI and Bedrock named the window.
    defp gateway_attempts_body(attempt_errors) do
      %{
        "error" => %{"message" => "Bad Request", "type" => "AI_APICallError"},
        "providerMetadata" => %{
          "gateway" => %{
            "routing" => %{
              "originalModelId" => "xai/grok-4.7",
              "modelAttempts" => [
                %{
                  "success" => false,
                  "providerAttempts" =>
                    Enum.map(attempt_errors, fn {provider, words} ->
                      %{"provider" => provider, "success" => false, "error" => words}
                    end)
                }
              ]
            }
          }
        }
      }
    end

    defp vercel_overflow_chat(provider, body) do
      Req.Test.stub(__MODULE__, fn conn ->
        conn |> Plug.Conn.put_status(400) |> Req.Test.json(body)
      end)

      ChatCompletions.chat([%{role: "user", content: "x"}], [],
        api_key: "vck-test",
        provider: provider,
        model: "spacexai/grok-4.7",
        base_url: "https://ai-gateway.vercel.sh/v1",
        req_options: [plug: {Req.Test, __MODULE__}]
      )
    end

    test "a Vercel AI Gateway 400 whose overflow is named only by an upstream attempt" do
      body =
        gateway_attempts_body([
          {"xai",
           "invalid-argument: Failed to start sampling: [input_too_large] The prompt is too " <>
             "long for this model's context window (1041250 tokens > 500000 tokens)"},
          {"bedrock",
           "The model returned the following errors: Your input exceeds the context window " <>
             "of this model. Please adjust your input and try again."},
          {"vertex", "Bad Request"}
        ])

      assert {:error, :context_length_exceeded} = vercel_overflow_chat(:vercel, body)
    end

    test "a Vercel AI Gateway 400 whose attempts name no overflow stays a provider error" do
      body =
        gateway_attempts_body([
          {"xai",
           "'file part media type application/pdf as inline data (xAI Responses requires a " <>
             "URL or a Files API reference for non-image files)' functionality not supported."},
          {"vertex", "Bad Request"}
        ])

      assert {:error,
              {:provider_error, %{provider: :vercel, status: 400, message: "Bad Request"}}} =
               vercel_overflow_chat(:vercel, body)
    end

    test "another provider's body is read as before, attempts or not" do
      body =
        gateway_attempts_body([{"xai", "The prompt is too long for this model's context window"}])

      assert {:error, {:provider_error, %{provider: :openrouter, status: 400}}} =
               vercel_overflow_chat(:openrouter, body)
    end
  end

  describe "continue/3 screenshot retention" do
    @screenshot_label "Image returned by the preceding tool call:"
    @screenshot_elided "[the image the preceding tool result describes was dropped to bound context: it is a record of a past look, not a current view, and no coordinate or id in it can be used]"

    test "keeps only the most recent N screenshots; older image bytes are elided" do
      test_pid = self()
      png = <<137, 80, 78, 71>>

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:request_messages, Jason.decode!(body)["messages"]})
        Req.Test.json(conn, text_response_body())
      end)

      # Two screenshot follow-up turns already in history (older), plus a fresh one
      # from this turn's tool result → three total; cap of 1 keeps only the newest.
      old_shot = %{role: "user", content: @screenshot_label, parts: [img_part(png, "old")]}

      provider_state = %{
        messages: [%{role: "user", content: "go"}, old_shot, old_shot],
        assistant: %{role: "assistant", content: "", tool_calls: []},
        capabilities: [capability()]
      }

      tool_results = [%{call_id: "c1", output: "captured", images: [img_part(png, "new")]}]

      {:ok, _turn} =
        ChatCompletions.continue(provider_state, tool_results,
          api_key: "sk-test",
          provider: :openai,
          model: "gpt-5.4-mini",
          base_url: "https://api.openai.com/v1",
          max_retained_screenshots: 1,
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      assert_received {:request_messages, messages}

      image_parts =
        messages
        |> Enum.flat_map(fn m -> List.wrap(m["content"]) end)
        |> Enum.filter(&(is_map(&1) and &1["type"] == "image_url"))

      # exactly one screenshot keeps its bytes (the newest), the two older are elided
      assert length(image_parts) == 1
      assert Enum.count(messages, &(&1["content"] == @screenshot_elided)) == 2
    end

    test "an inbound user image is never elided by retention" do
      test_pid = self()
      png = <<137, 80, 78, 71>>

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:request_messages, Jason.decode!(body)["messages"]})
        Req.Test.json(conn, text_response_body())
      end)

      # A real user image (no screenshot label) plus an older screenshot carrier.
      user_image = %{role: "user", content: "look", parts: [img_part(png, "user")]}
      old_shot = %{role: "user", content: @screenshot_label, parts: [img_part(png, "old")]}

      provider_state = %{
        messages: [user_image, old_shot],
        assistant: %{role: "assistant", content: "", tool_calls: []},
        capabilities: [capability()]
      }

      tool_results = [%{call_id: "c1", output: "captured", images: [img_part(png, "new")]}]

      {:ok, _turn} =
        ChatCompletions.continue(provider_state, tool_results,
          api_key: "sk-test",
          provider: :openai,
          model: "gpt-5.4-mini",
          base_url: "https://api.openai.com/v1",
          max_retained_screenshots: 1,
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      assert_received {:request_messages, messages}

      # The user's own image survives even though it predates the kept screenshot.
      user_msg = Enum.find(messages, &(&1["content"] != nil and is_list(&1["content"])))

      assert Enum.any?(
               List.wrap(user_msg["content"]),
               &(is_map(&1) and &1["type"] == "image_url")
             )
    end

    defp img_part(data, _tag), do: %{type: :image, mime_type: "image/png", data: data}
  end

  describe "continue/3" do
    test "appends assistant + tool result messages and re-posts" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Jason.decode!(body)

        roles = Enum.map(decoded["messages"], & &1["role"])
        assert "tool" in roles

        Req.Test.json(conn, text_response_body())
      end)

      provider_state = %{
        messages: [%{role: "user", content: "Hi"}],
        assistant: %{role: "assistant", content: "", tool_calls: []},
        capabilities: [capability()]
      }

      tool_results = [%{call_id: "call_abc", output: "echoed"}]

      {:ok, turn} =
        ChatCompletions.continue(provider_state, tool_results,
          api_key: "sk-test",
          provider: :openai,
          model: "gpt-5.4-mini",
          base_url: "https://api.openai.com/v1",
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      assert turn.content == "Hi there"
    end

    # Mistral's strict validator 422s on an assistant message that carries
    # empty-string `content` alongside `tool_calls`; the cross-ecosystem fix
    # (langchain #21196, litellm #13355, vllm #38738) is to omit the `content`
    # key entirely in that case. OpenAI/OpenRouter/Ollama tolerate the
    # omission, so one wire shape stays valid on every ChatCompletions provider.
    test "omits content from assistant messages carrying tool_calls" do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Jason.decode!(body)
        assistant = Enum.find(decoded["messages"], &(&1["role"] == "assistant"))
        send(test_pid, {:assistant_message, assistant})

        Req.Test.json(conn, text_response_body())
      end)

      provider_state = %{
        messages: [%{role: "user", content: "Hi"}],
        assistant: %{
          role: "assistant",
          content: "",
          tool_calls: [
            %{
              "id" => "abc123def",
              "type" => "function",
              "function" => %{"name" => "echo", "arguments" => "{}"}
            }
          ]
        },
        capabilities: [capability()]
      }

      tool_results = [%{call_id: "abc123def", output: "echoed"}]

      {:ok, _turn} =
        ChatCompletions.continue(provider_state, tool_results,
          api_key: "key",
          provider: :mistral,
          model: "mistral-large-latest",
          base_url: "https://api.mistral.ai/v1",
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      assert_receive {:assistant_message, assistant}
      refute Map.has_key?(assistant, "content")
      assert [%{"id" => "abc123def"}] = assistant["tool_calls"]
    end

    test "an image-bearing tool result emits a text tool message then a subsequent user image turn" do
      png = <<137, 80, 78, 71>>
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:body, Jason.decode!(body)})
        Req.Test.json(conn, text_response_body())
      end)

      provider_state = %{
        messages: [%{role: "user", content: "Hi"}],
        assistant: %{role: "assistant", content: "", tool_calls: []},
        capabilities: [capability()]
      }

      tool_results = [
        %{
          call_id: "call_shot",
          output: "captured",
          images: [%{type: :image, mime_type: "image/png", data: png}]
        }
      ]

      {:ok, _turn} =
        ChatCompletions.continue(provider_state, tool_results,
          api_key: "sk-test",
          provider: :openai,
          model: "gpt-5.4-mini",
          base_url: "https://api.openai.com/v1",
          req_options: [plug: {Req.Test, __MODULE__}]
        )

      assert_receive {:body, decoded}
      messages = decoded["messages"]

      # The tool message keeps the call/result pairing; the screenshot rides a
      # SUBSEQUENT user turn (a `tool` message is text-only on this surface).
      assert Enum.map(messages, & &1["role"]) == ["user", "assistant", "tool", "user"]

      tool_msg = Enum.find(messages, &(&1["role"] == "tool"))
      assert tool_msg["tool_call_id"] == "call_shot"
      assert tool_msg["content"] == "captured"

      image_user = List.last(messages)
      assert [text_part, image_part] = image_user["content"]

      assert text_part == %{
               "type" => "text",
               "text" => "Image returned by the preceding tool call:"
             }

      assert image_part["type"] == "image_url"
      assert image_part["image_url"]["url"] == "data:image/png;base64," <> Base.encode64(png)
    end

    # IN_LOOP_CONTEXT_OVERFLOW.md §3.3: the loop's `call_id => digest` map
    # rewrites replayed history only; this step's tool messages are the loop's own.
    test "replayed tool messages carry their substitution; this step's do not" do
      baseline = substitution_continue_messages([])

      substituted =
        substitution_continue_messages(
          tool_result_substitutions: %{"call_a" => "digest a", "call_new" => "digest new"}
        )

      # History, this step's assistant turn, its tool message: nothing added or dropped.
      assert length(substituted) == length(substitution_prior_messages()) + 2
      assert substituted == List.update_at(baseline, 2, &Map.put(&1, "content", "digest a"))
      assert Enum.at(substituted, 3)["content"] == "raw b"

      assert Enum.map(substituted, & &1["tool_call_id"]) ==
               [nil, nil, "call_a", "call_b", nil, "call_new"]

      assert List.last(substituted) == %{
               "role" => "tool",
               "tool_call_id" => "call_new",
               "content" => "fresh"
             }
    end

    test "an absent or empty substitution map leaves the replayed messages as they are today" do
      baseline = substitution_continue_messages([])

      assert substitution_continue_messages(tool_result_substitutions: %{}) == baseline
      assert Enum.map(Enum.slice(baseline, 2, 2), & &1["content"]) == ["raw a", "raw b"]
    end

    defp raw_tool_call(id) do
      %{
        "id" => id,
        "type" => "function",
        "function" => %{"name" => "echo", "arguments" => "{}"}
      }
    end

    defp substitution_prior_messages do
      [
        %{role: "user", content: "go"},
        %{
          role: "assistant",
          content: "",
          tool_calls: [raw_tool_call("call_a"), raw_tool_call("call_b")]
        },
        %{role: "tool", tool_call_id: "call_a", content: "raw a"},
        %{role: "tool", tool_call_id: "call_b", content: "raw b"}
      ]
    end

    defp substitution_continue_messages(extra_opts) do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:request_messages, Jason.decode!(body)["messages"]})
        Req.Test.json(conn, text_response_body())
      end)

      provider_state = %{
        messages: substitution_prior_messages(),
        assistant: %{role: "assistant", content: "", tool_calls: [raw_tool_call("call_new")]},
        capabilities: [capability()]
      }

      opts =
        Keyword.merge(
          [
            api_key: "sk-test",
            provider: :openai,
            model: "gpt-5.4-mini",
            base_url: "https://api.openai.com/v1",
            req_options: [plug: {Req.Test, __MODULE__}]
          ],
          extra_opts
        )

      {:ok, _turn} =
        ChatCompletions.continue(
          provider_state,
          [%{call_id: "call_new", output: "fresh"}],
          opts
        )

      assert_receive {:request_messages, messages}
      messages
    end
  end

  describe "cache token detail" do
    defp cached_response_body(details) do
      %{
        "model" => "gpt-5.4-mini",
        "choices" => [%{"message" => %{"role" => "assistant", "content" => "hi"}}],
        "usage" =>
          Map.merge(
            %{"prompt_tokens" => 1_000, "completion_tokens" => 40, "total_tokens" => 1_040},
            details
          )
      }
    end

    test "parse_response carries the cached-input subset alongside unchanged totals" do
      turn =
        ChatCompletions.parse_response(
          cached_response_body(%{"prompt_tokens_details" => %{"cached_tokens" => 768}})
        )

      assert turn.usage == %{
               prompt_tokens: 1_000,
               completion_tokens: 40,
               total_tokens: 1_040,
               cached_input_tokens: 768
             }
    end

    test "parse_response omits the cached key when the vendor reported no details" do
      turn = ChatCompletions.parse_response(cached_response_body(%{}))

      assert turn.usage == %{prompt_tokens: 1_000, completion_tokens: 40, total_tokens: 1_040}
    end

    test "parse_response keeps a reported zero distinguishable from an unreported count" do
      turn =
        ChatCompletions.parse_response(
          cached_response_body(%{"prompt_tokens_details" => %{"cached_tokens" => 0}})
        )

      assert turn.usage.cached_input_tokens == 0
    end

    test "parse_response refuses a malformed cached count rather than reporting zero" do
      body = cached_response_body(%{"prompt_tokens_details" => %{"cached_tokens" => "768"}})

      assert_raise ArgumentError, ~r/cached_tokens/, fn ->
        ChatCompletions.parse_response(body)
      end
    end

    test "the provider call event carries the cached count into the llm span" do
      test_pid = self()
      handler_id = "chat-completions-cached-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:fermix, :provider, :call],
        fn event, measurements, metadata, _config ->
          if self() == test_pid do
            send(test_pid, {:telemetry, event, measurements, metadata})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Req.Test.stub(__MODULE__, fn conn ->
        Req.Test.json(
          conn,
          cached_response_body(%{"prompt_tokens_details" => %{"cached_tokens" => 768}})
        )
      end)

      assert {:ok, _turn} =
               ChatCompletions.chat(
                 [%{role: "user", content: "hi"}],
                 [],
                 api_key: "sk-test",
                 provider: :openai,
                 model: "gpt-5.4-mini",
                 base_url: "https://api.openai.com/v1",
                 req_options: [plug: {Req.Test, __MODULE__}]
               )

      assert_receive {:telemetry, [:fermix, :provider, :call], _measurements, metadata}

      assert metadata.tokens == %{prompt: 1_000, completion: 40, cached: 768}
    end

    test "the provider call event omits the cached key when the vendor reported none" do
      test_pid = self()
      handler_id = "chat-completions-uncached-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:fermix, :provider, :call],
        fn event, measurements, metadata, _config ->
          if self() == test_pid do
            send(test_pid, {:telemetry, event, measurements, metadata})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Req.Test.stub(__MODULE__, fn conn -> Req.Test.json(conn, cached_response_body(%{})) end)

      assert {:ok, _turn} =
               ChatCompletions.chat(
                 [%{role: "user", content: "hi"}],
                 [],
                 api_key: "sk-test",
                 provider: :openai,
                 model: "gpt-5.4-mini",
                 base_url: "https://api.openai.com/v1",
                 req_options: [plug: {Req.Test, __MODULE__}]
               )

      assert_receive {:telemetry, [:fermix, :provider, :call], _measurements, metadata}

      assert metadata.tokens == %{prompt: 1_000, completion: 40}
    end
  end

  describe "supports_streaming?/0" do
    test "returns false" do
      refute ChatCompletions.supports_streaming?()
    end
  end

  defp pdf_messages(pdf) do
    [
      %{
        role: "user",
        content: "what is the lease number?",
        parts: [%{type: :document, mime_type: "application/pdf", data: pdf, name: "lease.pdf"}]
      }
    ]
  end
end
