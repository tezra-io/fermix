defmodule FermixCore.Providers.TelemetryTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.ComputerHistory.Summarizer
  alias FermixCore.ComputerTask.Planner
  alias FermixCore.Providers.Anthropic.Messages
  alias FermixCore.Providers.OpenAI
  alias FermixCore.Providers.OpenAI.ChatCompletions
  alias FermixCore.Providers.OpenAI.Responses
  alias FermixCore.Providers.Telemetry, as: ProviderTelemetry
  alias FermixCore.Providers.XAI.Responses, as: XAIResponses

  setup do
    handler = "provider-tel-test-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach(
      handler,
      [:fermix, :provider, :call],
      fn _event, measurements, metadata, _config ->
        send(test_pid, {:provider_call, measurements, metadata})
      end,
      nil
    )

    prior = Application.get_env(:fermix_core, :telemetry, [])

    on_exit(fn ->
      :telemetry.detach(handler)
      Application.put_env(:fermix_core, :telemetry, prior)
    end)

    :ok
  end

  defp set_capture_content(value) do
    Application.put_env(:fermix_core, :telemetry, capture_content: value)
  end

  test "folds correlation ids into provider metadata" do
    metadata = %{
      provider: :openai,
      model: "gpt-5",
      status: :ok,
      tokens: %{prompt: 10, completion: 4}
    }

    ProviderTelemetry.emit_call(metadata, 1234,
      session_id: "cron_job-9_3",
      parent_session: "main-2"
    )

    assert_receive {:provider_call, %{duration_ms: 1234}, meta}
    assert meta.provider == :openai
    assert meta.model == "gpt-5"
    assert meta.session_id == "cron_job-9_3"
    assert meta.parent_session == "main-2"
  end

  test "omits absent correlation ids" do
    ProviderTelemetry.emit_call(%{provider: :openai, model: "gpt-5"}, 10, session_id: "main-1")

    assert_receive {:provider_call, _measurements, meta}
    assert meta.session_id == "main-1"
    refute Map.has_key?(meta, :parent_session)
  end

  test "omits output/tool_calls when content capture is disabled" do
    set_capture_content(false)

    ProviderTelemetry.emit_call(%{provider: :openai, model: "gpt-5"}, 10,
      output: "the answer is 42",
      tool_calls: [%{"function" => %{"name" => "shell"}}]
    )

    assert_receive {:provider_call, _measurements, meta}
    refute Map.has_key?(meta, :output)
    refute Map.has_key?(meta, :tool_calls)
  end

  test "attaches output preview and tool-call names when content capture is enabled" do
    set_capture_content(true)

    ProviderTelemetry.emit_call(%{provider: :openai, model: "gpt-5"}, 10,
      output: "the answer is 42",
      tool_calls: [%{"function" => %{"name" => "shell"}}, %{name: "file_read"}]
    )

    assert_receive {:provider_call, _measurements, meta}
    assert meta.output == "the answer is 42"
    assert meta.tool_calls == ["shell", "file_read"]
  end

  # M97 D10: a computer-history summary call carries the owner's raw activity;
  # a trace or an Opik export keeping it would be a second raw store.
  test "a computer-history summary call never carries its content, capture on or not" do
    set_capture_content(true)
    agent = Summarizer.summarizer_agent()
    assert agent in ProviderTelemetry.content_withheld()

    ProviderTelemetry.emit_call(%{provider: :ollama, model: "llama3", agent: agent}, 10,
      session_id: "computer_history_summarize:1",
      input: "text=\"the owner's draft\"",
      output: "Drafted a note.",
      tool_calls: [%{name: "x"}]
    )

    assert_receive {:provider_call, %{duration_ms: 10}, meta}
    assert meta.content_withheld == true
    assert meta.session_id == "computer_history_summarize:1"
    refute Map.has_key?(meta, :input)
    refute Map.has_key?(meta, :output)
    refute Map.has_key?(meta, :tool_calls)
  end

  # M119: the window planner's request is the owner's spoken words and the
  # window's control names, and its answer quotes those words back.
  test "a window planner call never carries its content, capture on or not" do
    set_capture_content(true)
    agent = Planner.agent()
    assert agent in ProviderTelemetry.content_withheld()

    ProviderTelemetry.emit_call(%{provider: :mistral, model: "mistral-5-flash", agent: agent}, 10,
      session_id: "voice_delegation_3",
      input: "Instruction: Turn on Grid.",
      output: ~s({"goals":[],"stop":"ambiguous"})
    )

    assert_receive {:provider_call, %{duration_ms: 10}, meta}
    assert meta.content_withheld == true
    refute Map.has_key?(meta, :input)
    refute Map.has_key?(meta, :output)
  end

  test "the roll-up, which reads notes and never raw activity, keeps the capture setting" do
    set_capture_content(true)

    ProviderTelemetry.emit_call(
      %{provider: :ollama, model: "llama3", agent: "computer_history_rollup"},
      10,
      output: "Thread: the lease."
    )

    assert_receive {:provider_call, _measurements, meta}
    assert meta.output == "Thread: the lease."
    refute Map.has_key?(meta, :content_withheld)
  end

  # A vendor's error can quote the request word for word, so for a withheld
  # agent an adapter's log line names the status and the error kind alone.
  describe "an adapter's log line" do
    @echo "Turn on Grid in Layout"

    test "log_body/3 shows the body, or for a withheld agent only the kind" do
      assert ProviderTelemetry.log_body(%{"q" => @echo}, "main", :invalid_request) =~ @echo

      for agent <- ProviderTelemetry.content_withheld() do
        assert ProviderTelemetry.log_body(%{"q" => @echo}, agent, :invalid_request) ==
                 "invalid_request (body withheld)"
      end
    end

    test "a 200 sent as text/plain, for a withheld agent, logs its status and kind, not its body" do
      for adapter <- [Messages, Responses, ChatCompletions] do
        Req.Test.stub(__MODULE__, fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.send_resp(200, "Your request: #{@echo}")
        end)

        {result, log} = with_log(fn -> chat(adapter, Planner.agent()) end)

        assert log =~ "200 - #{kind(result)} (body withheld)", inspect(adapter)
        refute log =~ @echo, inspect(adapter)
      end
    end

    test "a 200 with choices and no usage, for a withheld agent, logs its status and kind, not its body" do
      Req.Test.stub(__MODULE__, fn conn ->
        Req.Test.json(conn, %{
          "model" => "qwen/qwen4-35b-a3b",
          "choices" => [
            %{"message" => %{"role" => "assistant", "content" => "Your request: #{@echo}"}}
          ]
        })
      end)

      {result, log} = with_log(fn -> chat(ChatCompletions, Planner.agent()) end)

      assert result == {:error, "Unexpected response format"}
      assert log =~ "200 - unexpected_response (body withheld)"
      refute log =~ @echo
    end

    test "a 422 that echoes its input, for a withheld agent, logs its status and kind, not its body" do
      for adapter <- [Messages, Responses, ChatCompletions] do
        stub_echo(422)
        {result, log} = with_log(fn -> chat(adapter, Planner.agent()) end)

        assert {:error, {:provider_error, %{status: 422}}} = result
        assert log =~ "422 - #{kind(result)} (body withheld)", inspect(adapter)
        refute log =~ @echo, inspect(adapter)
      end
    end

    test "the xAI Responses and OpenAI base adapters log a withheld agent's 422 by status and kind" do
      for {name, call} <- [{"xAI", &xai_chat/1}, {"OpenAI base", &openai_base_chat/1}] do
        stub_echo(422)
        {result, log} = with_log(fn -> call.(Planner.agent()) end)

        assert log =~ "422 - #{kind(result)} (body withheld)", name
        refute log =~ @echo, name

        stub_echo(422)
        {_result, log} = with_log(fn -> call.("main") end)
        assert log =~ @echo, name
      end
    end

    test "the OpenAI base adapter logs a withheld agent's unreadable 200 by status and kind" do
      Req.Test.stub(__MODULE__, &Req.Test.json(&1, %{"answer" => @echo}))
      {result, log} = with_log(fn -> openai_base_chat(Planner.agent()) end)

      assert result == {:error, "Unexpected response format"}
      assert log =~ "unexpected_response (body withheld)"
      refute log =~ @echo
    end

    test "for any other agent the line keeps the vendor's body" do
      for adapter <- [Messages, Responses, ChatCompletions] do
        stub_echo(422)
        {_result, log} = with_log(fn -> chat(adapter, "main") end)

        assert log =~ @echo, inspect(adapter)
        refute log =~ "body withheld", inspect(adapter)
      end
    end

    test "a 422 that echoes its input, for a withheld agent, gives the event's error the kind only" do
      for adapter <- [Messages, Responses, ChatCompletions] do
        stub_echo(422)
        {result, _log} = with_log(fn -> chat(adapter, Planner.agent()) end)

        assert_receive {:provider_call, _measurements, %{agent: "window_planner"} = meta}
        assert %{status: :error, error_status: 422, content_withheld: true} = meta
        assert meta.error == "#{kind(result)} (body withheld)", inspect(adapter)
        refute inspect(meta) =~ @echo, inspect(adapter)
      end
    end

    test "for any other agent the event's error keeps the vendor's words" do
      for adapter <- [Messages, Responses, ChatCompletions] do
        stub_echo(422)
        {_result, _log} = with_log(fn -> chat(adapter, "main") end)

        assert_receive {:provider_call, _measurements, %{agent: "main"} = meta}
        assert meta.error =~ @echo, inspect(adapter)
      end
    end

    defp stub_echo(status) do
      Req.Test.stub(__MODULE__, fn conn ->
        conn
        |> Plug.Conn.put_status(status)
        |> Req.Test.json(%{
          "error" => %{"type" => "invalid_request_error", "message" => "Cannot read '#{@echo}'"}
        })
      end)
    end

    defp kind({:error, {:provider_error, %{kind: kind}}}), do: kind
    defp kind({:error, "Unexpected response format"}), do: :unexpected_response

    defp chat(adapter, agent) do
      adapter.chat([%{role: "user", content: @echo}], [], adapter_opts(adapter, agent))
    end

    defp adapter_opts(Messages, agent),
      do: [model: "claude-haiku-5-5", base_url: "https://api.anthropic.com/v1"] ++ common(agent)

    defp adapter_opts(Responses, agent),
      do: [model: "gpt-6.1-terra", base_url: "https://api.openai.com/v1"] ++ common(agent)

    defp adapter_opts(ChatCompletions, agent) do
      [
        provider: :openrouter,
        model: "qwen/qwen4-35b-a3b",
        base_url: "https://openrouter.ai/api/v1"
      ] ++
        common(agent)
    end

    defp xai_chat(agent) do
      XAIResponses.chat(
        [%{role: "user", content: @echo}],
        [],
        [model: "grok-5", base_url: "https://api.x.ai/v1"] ++ common(agent)
      )
    end

    defp openai_base_chat(agent) do
      OpenAI.chat([%{role: "user", content: @echo}],
        api_key: "sk-test",
        auth_mode: :api_key,
        model: "gpt-6.1-terra",
        base_url: "https://api.openai.com/v1",
        agent: agent,
        req_options: [plug: {Req.Test, __MODULE__}]
      )
    end

    defp common(agent) do
      [api_key: "sk-test", agent: agent, req_options: [plug: {Req.Test, __MODULE__}]]
    end
  end
end
