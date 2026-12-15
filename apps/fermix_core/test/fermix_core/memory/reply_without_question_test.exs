defmodule FermixCore.Memory.ReplyWithoutQuestionTest do
  @moduledoc """
  A write that fails for good drops its conversation from the store's memory,
  and the steps queued behind it still run. So when a user message's write
  fails and the reply's lands, the stored history holds an assistant's reply
  with no user message before it. That history must stay usable: a path that
  refused it would wedge the conversation until `/new`, as a summary that did
  not lead once did.

  It takes three shapes: the reply first in the conversation, a reply after
  another reply, and a reply after a compaction's summary. None is new: a
  check-in or a heal notice written to an empty conversation, one written
  after a reply, and a compaction that keeps only its newest turn leave the
  same. Every path takes them: a turn's own preparation and its commit
  (`TurnRunner.run/3`, `commit/4`), and each provider adapter's request.

  The adapters' HTTP is a stand-in here, so this pins what Fermix sends and
  that it refuses nothing, not what a vendor answers.
  """

  use ExUnit.Case, async: true

  alias FermixCore.Agents.RuntimeContext
  alias FermixCore.Agents.TurnRunner
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Providers.Anthropic.Messages
  alias FermixCore.Providers.OpenAI.ChatCompletions
  alias FermixCore.Providers.OpenAI.ChatGPTPlan
  alias FermixCore.Providers.OpenAI.Responses
  alias FermixCore.Providers.XAI.Responses, as: XaiResponses

  @summary %{
    role: "system",
    content: "Conversation checkpoint summary:\nThe owner is taking the Saturday ferry."
  }
  @question %{role: "user", content: "When does the ferry leave Port Alder on Saturday?"}
  @reply %{role: "assistant", content: "The first Saturday ferry leaves Port Alder at 07:40."}
  @check_in %{role: "assistant", content: "Did the Port Alder ferry work out on Saturday?"}
  @now "And the return ferry on Sunday evening?"
  @answer "The last one back leaves at 18:15."

  # The history the store holds once a user message's write failed for good
  # and the reply queued behind it landed, by where the reply then stands.
  @shapes [
    {"the reply first in the conversation", [@reply]},
    {"a reply after another reply", [@question, @check_in, @reply]},
    {"a reply after a compaction's summary", [@summary, @reply]}
  ]

  defmodule NoopReviewer do
    def start_background(_opts), do: :ok
  end

  defmodule MainAgentStub do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(_opts), do: {:ok, nil}

    @impl true
    def handle_cast(_notice, state), do: {:noreply, state}
  end

  # Answers every call with one reply and tells the test what it was sent.
  defmodule RecordingAdapter do
    @behaviour FermixCore.Providers.Adapter

    @impl true
    def chat(messages, _capabilities, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:sent, Enum.map(messages, &{&1.role, &1.content})})

      {:ok,
       %{
         content: Keyword.fetch!(opts, :answer),
         tool_calls: [],
         provider_state: %{},
         usage: %{prompt_tokens: 20, completion_tokens: 1, total_tokens: 21},
         model: "mock-model"
       }}
    end

    @impl true
    def continue(_provider_state, _tool_results, _opts), do: {:error, :unexpected_continue}

    @impl true
    def to_provider_tools(capabilities), do: capabilities

    @impl true
    def parse_tool_calls(_response), do: []

    @impl true
    def parse_response(response), do: response

    @impl true
    def supports_streaming?, do: false
  end

  describe "a turn in a conversation whose history holds a reply with no question before it" do
    for {shape, history} <- @shapes do
      test "runs on it and commits its own reply after it: #{shape}" do
        history = unquote(Macro.escape(history))
        ctx = start_conversation(history)
        message = message(ctx.chat_id, @now)

        assert {:ok, @answer, _context_tokens} =
                 TurnRunner.run(message, run_state(ctx), fn _part -> :ok end)

        # The model is sent the history's turns as the store holds them,
        # then the message it answers, after a leading run of system messages
        # that holds the history's summary beside the turn's own.
        assert_receive {:sent, sent}
        {prompt, turns} = Enum.split_while(sent, fn {role, _content} -> role == "system" end)
        {summaries, stored_turns} = Enum.split_with(history, &(&1.role == "system"))
        assert turns == pairs(stored_turns) ++ [{"user", @now}]
        assert pairs(summaries) -- prompt == []

        assert :ok = TurnRunner.commit(message, commit_state(ctx), @answer, ran(21))

        assert pairs(ConversationStore.get_history(ctx.key, server: ctx.store)) ==
                 pairs(history) ++ [{"user", @now}, {"assistant", @answer}]
      end
    end
  end

  describe "a provider adapter's request for such a history" do
    for {shape, history} <- @shapes do
      test "is built and sent, with the roles as the history holds them: #{shape}" do
        history = unquote(Macro.escape(history))
        transcript = [%{role: "system", content: "base prompt"}] ++ history ++ [user(@now)]
        turns = history |> Enum.reject(&(&1.role == "system")) |> Enum.map(& &1.role)

        for {adapter, chat, answer, roles} <- adapters() do
          stub = stub(answer)

          assert {:ok, _turn} = chat.(transcript, plug: {Req.Test, stub}),
                 "#{adapter} refused the history"

          assert_receive {:request, ^stub, request}
          # A summary joins the system prompt wherever the adapter sends one
          # apart; Chat Completions sends each system message in place.
          assert Enum.reject(roles.(request), &(&1 == "system")) == turns ++ ["user"],
                 "#{adapter} sent other roles"
        end
      end
    end
  end

  defp adapters do
    [
      {"Anthropic Messages",
       fn messages, req ->
         Messages.chat(messages, [],
           api_key: "sk-ant-test",
           model: "claude-sonnet-4-6",
           base_url: "https://api.anthropic.com/v1",
           req_options: req
         )
       end, &Req.Test.json(&1, anthropic_answer()), &message_roles/1},
      {"OpenAI Chat Completions",
       fn messages, req ->
         ChatCompletions.chat(messages, [],
           api_key: "sk-test",
           provider: :openai,
           model: "gpt-5.4-mini",
           base_url: "https://api.openai.com/v1",
           req_options: req
         )
       end, &Req.Test.json(&1, chat_completions_answer()), &message_roles/1},
      {"OpenAI Responses",
       fn messages, req ->
         Responses.chat(messages, [],
           api_key: "sk-test",
           model: "gpt-5.4-mini",
           base_url: "https://api.openai.com/v1",
           req_options: req
         )
       end, &Req.Test.json(&1, responses_answer("gpt-5.4-mini")), &input_roles/1},
      {"xAI Responses",
       fn messages, req ->
         XaiResponses.chat(messages, [],
           api_key: "xai-test-key",
           model: "grok-4",
           base_url: "https://api.x.ai/v1",
           req_options: req
         )
       end, &Req.Test.json(&1, responses_answer("grok-4")), &input_roles/1},
      {"OpenAI Codex (ChatGPT plan)",
       fn messages, req ->
         ChatGPTPlan.chat(messages, [],
           access_token: "plan-token",
           model: "gpt-6.1-sol",
           base_url: "https://api.openai.com/v1",
           req_options: req
         )
       end, &stream(&1, responses_stream()), &input_roles/1}
    ]
  end

  defp message_roles(%{"messages" => messages}), do: Enum.map(messages, & &1["role"])
  defp input_roles(%{"input" => input}), do: Enum.map(input, & &1["role"])

  # A stand-in for the vendor: it tells the test the request and answers.
  defp stub(answer) do
    stub = :"reply_without_question_#{System.unique_integer([:positive])}"
    test_pid = self()

    Req.Test.stub(stub, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:request, stub, Jason.decode!(body)})
      answer.(conn)
    end)

    stub
  end

  defp stream(conn, body) do
    conn
    |> Plug.Conn.put_resp_header("content-type", "text/event-stream")
    |> Plug.Conn.send_resp(200, body)
  end

  defp anthropic_answer do
    %{
      "id" => "msg_01",
      "model" => "claude-sonnet-4-6",
      "stop_reason" => "end_turn",
      "content" => [%{"type" => "text", "text" => @answer}],
      "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
    }
  end

  defp chat_completions_answer do
    %{
      "model" => "gpt-5.4-mini",
      "choices" => [
        %{"message" => %{"role" => "assistant", "content" => @answer}, "model" => "gpt-5.4-mini"}
      ],
      "usage" => %{"prompt_tokens" => 5, "completion_tokens" => 3, "total_tokens" => 8}
    }
  end

  defp responses_answer(model) do
    %{
      "model" => model,
      "output" => [
        %{
          "type" => "message",
          "id" => "msg_1",
          "content" => [%{"type" => "output_text", "text" => @answer}]
        }
      ],
      "usage" => %{"input_tokens" => 9, "output_tokens" => 3}
    }
  end

  defp responses_stream do
    item = %{
      "type" => "message",
      "id" => "msg_1",
      "content" => [%{"type" => "output_text", "text" => @answer}]
    }

    Enum.map_join(
      [
        %{"type" => "response.output_item.done", "output_index" => 0, "item" => item},
        %{
          "type" => "response.completed",
          "response" => %{
            "model" => "gpt-6.1-sol",
            "status" => "completed",
            "usage" => %{"input_tokens" => 11, "output_tokens" => 2}
          }
        }
      ],
      &("data: " <> Jason.encode!(&1) <> "\n\n")
    )
  end

  # A store with no Repo holding `history`, as a load would have put it.
  defp start_conversation(history) do
    unique = System.unique_integer([:positive])
    store = :"reply_without_question_store_#{unique}"
    registry = :"reply_without_question_registry_#{unique}"
    start_supervised!({ConversationStore, name: store, repo: nil}, id: store)
    start_supervised!({CapabilityRegistry, name: registry}, id: registry)
    main_agent = start_supervised!({MainAgentStub, []})
    key = {"telegram", "reply_without_question_#{unique}", :root}
    :ok = ConversationStore.replace_history(key, history, server: store)
    %{store: store, registry: registry, main_agent: main_agent, key: key, chat_id: elem(key, 1)}
  end

  defp message(chat_id, content) do
    %{
      channel: "telegram",
      chat_id: chat_id,
      sender: "user",
      content: content,
      source_trust: :operator
    }
  end

  defp user(content), do: %{role: "user", content: content}
  defp pairs(messages), do: Enum.map(messages, &{&1.role, &1.content})

  defp adapter_opts, do: [model: "mock-model", test_pid: self(), answer: @answer]

  defp run_state(ctx) do
    %{
      adapter: RecordingAdapter,
      adapter_opts: adapter_opts(),
      provider: nil,
      adapter_overrides: [],
      capability_registry: ctx.registry,
      conversation_store: ctx.store,
      runtime_context: runtime_context(),
      memory_agent_id: "main",
      memory_owner_id: "default",
      skill_registry: nil,
      agent_supervisor: nil,
      task_supervisor: self(),
      journal_base_dir: nil,
      memory_store: nil,
      memory_repo: nil,
      last_context_tokens: 21
    }
  end

  # What `run/5` hands its commit, for a test that commits a turn it did not run.
  defp ran(context_tokens), do: %{context_tokens: context_tokens, session_id: "main-41"}

  defp commit_state(ctx) do
    %{
      adapter: RecordingAdapter,
      adapter_opts: adapter_opts(),
      provider: nil,
      adapter_overrides: [],
      conversation_store: ctx.store,
      memory_agent_id: "main",
      memory_owner_id: "default",
      memory_reviewer: NoopReviewer,
      memory_repo: nil,
      task_supervisor: self(),
      main_agent_server: ctx.main_agent,
      review_interval_hours: 24,
      review_max_messages: 50,
      review_input_token_budget: 4_000,
      review_failure_backoff_ms: 60_000,
      compaction_failures: %{}
    }
  end

  defp runtime_context do
    profile = %{
      trust: :operator,
      capabilities: [],
      runtime_message: %{role: "system", content: "runtime contract"},
      runtime_accounting: %{part: :runtime}
    }

    guest = %{profile | trust: :guest}

    %RuntimeContext{
      agent_id: "main",
      built_at_ms: 0,
      base_messages: [%{role: "system", content: "base prompt"}],
      stable_messages: [%{role: "system", content: "base prompt"}],
      volatile_messages: [],
      base_accounting: [],
      available_skills: [],
      operator_profile: profile,
      guest_profile: guest,
      harness_free_profiles: %{operator: profile, guest: guest}
    }
  end
end
