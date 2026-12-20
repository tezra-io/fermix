defmodule FermixCore.Providers.OpenAI.Responses do
  @moduledoc """
  OpenAI Responses API adapter — `api.openai.com/v1/responses`.

  The Responses API is item-list, not message-list. A response is
  `output: [item, item, ...]` and the next request is `input: [previous
  items + new items]`. Three item types matter:

  | Type                 | Direction  | Required fields                             |
  |----------------------|------------|---------------------------------------------|
  | `function_call`      | model → us | `call_id`, `name`, `arguments`, `id`        |
  | `function_call_output` | us → model | `call_id`, `output`                        |
  | `reasoning`          | model → us | `id`, `encrypted_content`                   |

  Continuation:
    1. `chat/3` posts `instructions` + initial `input` + `tools`. Returns
       `provider_state` holding the instructions, the prior input, every
       output item, and the tools list.
    2. `AgentLoop` executes tool calls and hands results back to
       `continue/3`.
    3. `continue/3` builds next `input = prior_input ++ output_items ++
       function_call_outputs` and posts again with the same `instructions`:
       with `store: false` nothing is kept server-side, so a step that left
       them out would run without the system prompt. Reasoning items pass
       through `output_items` unchanged so the model can resume its
       chain of thought.

  Wire-shape conversion (tool list, item-list `input`, item-list
  `output` parsing, `call_id` fallback) lives in `OpenAI.ResponsesShared`
  and is shared with `OpenAI.ChatGPTPlan`. Only the URL, headers, and the
  fact that this surface is non-streaming differ here.
  """

  @behaviour FermixCore.Providers.Adapter

  alias FermixCore.Auth.TokenManager
  alias FermixCore.Net.HttpClient
  alias FermixCore.Net.TimeoutPolicy
  alias FermixCore.Providers.Error, as: ProviderError
  alias FermixCore.Providers.OpenAI.ResponsesShared
  alias FermixCore.Providers.Telemetry, as: ProviderTelemetry

  require Logger

  @default_base_url "https://api.openai.com/v1"

  # No temperature: every model this adapter serves (the gpt-5 reasoning
  # family) rejects the param with a 400 "Unsupported parameter" — sampling
  # control on this API is the `reasoning` effort field. A caller-supplied
  # :temperature opt is deliberately ignored.

  @impl true
  def chat(messages, capabilities, opts) when is_list(messages) and is_list(capabilities) do
    {req_options, opts} = Keyword.pop(opts, :req_options, [])

    with {:ok, bearer} <- fetch_bearer_token(opts) do
      do_chat(messages, capabilities, bearer, req_options, opts)
    end
  end

  defp do_chat(messages, capabilities, bearer, req_options, opts) do
    model = Keyword.fetch!(opts, :model)
    base_url = Keyword.get(opts, :base_url, @default_base_url)

    {instructions, input} = ResponsesShared.build_input(messages)
    tools = ResponsesShared.to_provider_tools(capabilities)
    invariant_metrics = ResponsesShared.invariant_metrics(tools, capabilities)
    reasoning_effort = Keyword.get(opts, :reasoning_effort)
    reasoning = ResponsesShared.maybe_reasoning_field(reasoning_effort, :openai)
    text = text_field(opts)

    body =
      %{model: model, input: input, store: false}
      |> maybe_put(:instructions, instructions)
      |> maybe_put(:tools, tools)
      |> maybe_put(:reasoning, reasoning)
      |> maybe_put(:text, text)
      |> maybe_put(:max_output_tokens, Keyword.get(opts, :max_output_tokens))
      |> maybe_put(:service_tier, service_tier(Keyword.get(opts, :speed)))

    turn_state = %{
      model: model,
      instructions: instructions,
      input: input,
      tools: tools,
      capabilities: capabilities,
      agent: Keyword.get(opts, :agent),
      session_id: Keyword.get(opts, :session_id),
      parent_session: Keyword.get(opts, :parent_session),
      reasoning_effort: reasoning_effort,
      speed: Keyword.get(opts, :speed),
      invariant_metrics: invariant_metrics,
      request_metrics:
        Map.merge(ResponsesShared.input_metrics(input, instructions), invariant_metrics)
    }

    post(base_url, bearer, body, req_options, turn_state)
  end

  @impl true
  def continue(provider_state, tool_results, opts) do
    {req_options, opts} = Keyword.pop(opts, :req_options, [])

    with {:ok, bearer} <- fetch_bearer_token(opts) do
      do_continue(provider_state, tool_results, bearer, req_options, opts)
    end
  end

  defp do_continue(provider_state, tool_results, bearer, req_options, opts) do
    model = Keyword.fetch!(opts, :model)
    base_url = Keyword.get(opts, :base_url, @default_base_url)

    %{
      instructions: instructions,
      input: prior_input,
      output_items: output_items,
      tools: tools,
      capabilities: caps
    } = provider_state

    # invariant_metrics is precomputed once per turn in the chat/continue path
    # and carried in provider_state; recompute here only if an isolated caller
    # built the state without it (identical value — memoization, not a fallback).
    invariant_metrics =
      Map.get(provider_state, :invariant_metrics) ||
        ResponsesShared.invariant_metrics(tools, caps)

    reasoning_effort = Keyword.get(opts, :reasoning_effort)
    reasoning = ResponsesShared.maybe_reasoning_field(reasoning_effort, :openai)
    text = text_field(opts)
    outputs = ResponsesShared.build_function_call_outputs(tool_results)

    history =
      ResponsesShared.substitute_tool_results(
        prior_input,
        Keyword.get(opts, :tool_result_substitutions, %{})
      )

    next_input =
      (history ++ output_items ++ outputs)
      |> ResponsesShared.retain_screenshots(Keyword.get(opts, :max_retained_screenshots))

    body =
      %{model: model, input: next_input, store: false}
      |> maybe_put(:instructions, instructions)
      |> maybe_put(:tools, tools)
      |> maybe_put(:reasoning, reasoning)
      |> maybe_put(:text, text)
      |> maybe_put(:max_output_tokens, Keyword.get(opts, :max_output_tokens))
      |> maybe_put(:service_tier, service_tier(Keyword.get(opts, :speed)))

    turn_state = %{
      model: model,
      instructions: instructions,
      input: next_input,
      tools: tools,
      capabilities: caps,
      agent: Keyword.get(opts, :agent),
      session_id: Keyword.get(opts, :session_id),
      parent_session: Keyword.get(opts, :parent_session),
      reasoning_effort: reasoning_effort,
      speed: Keyword.get(opts, :speed),
      invariant_metrics: invariant_metrics,
      request_metrics:
        Map.merge(ResponsesShared.input_metrics(next_input, instructions), invariant_metrics)
    }

    post(base_url, bearer, body, req_options, turn_state)
  end

  @impl true
  def to_provider_tools(capabilities), do: ResponsesShared.to_provider_tools(capabilities)

  @impl true
  def parse_tool_calls(response), do: ResponsesShared.parse_tool_calls(response)

  @impl true
  def parse_response(body) when is_map(body) do
    {:ok, turn} = ResponsesShared.build_turn(body, body["model"] || "unknown", [], [], [])
    turn
  end

  @impl true
  def supports_streaming?, do: false

  defp post(base_url, bearer, body, req_options, turn_state) do
    start = System.monotonic_time(:millisecond)

    result =
      Req.new(
        url: "#{base_url}/responses",
        method: :post,
        json: body,
        receive_timeout: TimeoutPolicy.receive_timeout_for(:llm_buffered),
        headers: [
          {"authorization", "Bearer #{bearer}"},
          {"content-type", "application/json"}
        ]
      )
      |> HttpClient.merge(req_options)
      |> HttpClient.request("OpenAI Responses")
      |> handle_response(turn_state)

    duration_ms = System.monotonic_time(:millisecond) - start
    emit_telemetry(result, turn_state, duration_ms)
    result
  end

  defp handle_response({:ok, %Req.Response{status: 200, body: body}}, turn_state)
       when is_map(body) do
    {:ok, turn} =
      ResponsesShared.build_turn(
        body,
        turn_state.model,
        turn_state.input,
        turn_state.tools,
        turn_state.capabilities,
        turn_state.invariant_metrics
      )

    {:ok,
     %{
       turn
       | provider_state: Map.put(turn.provider_state, :instructions, turn_state.instructions)
     }
     |> Map.put(:service_tier, Map.get(body, "service_tier"))
     |> maybe_put(:refusal, refusal(turn.provider_state.output_items))}
  end

  # A vendor's body reaches the log only for an agent whose content is not
  # withheld (`ProviderTelemetry.log_body/3`).
  defp handle_response({:ok, %Req.Response{status: status, body: body}}, turn_state) do
    if ResponsesShared.context_length_error?(body) do
      {:error, :context_length_exceeded}
    else
      {:provider_error, %{kind: kind}} =
        error = ProviderError.api(:openai, :responses, status, body)

      shown = ProviderTelemetry.log_body(body, Map.get(turn_state, :agent), kind)
      Logger.error("OpenAI Responses API error: #{status} - #{shown}")
      {:error, error}
    end
  end

  defp handle_response({:error, %Req.TransportError{reason: reason}}, _turn_state) do
    Logger.error("OpenAI Responses transport error: #{inspect(reason)}")
    {:error, ProviderError.transport(:openai, :responses, reason)}
  end

  defp handle_response({:error, reason}, turn_state) do
    shown = ProviderTelemetry.log_body(reason, Map.get(turn_state, :agent), :request_failed)
    Logger.error("OpenAI Responses request failed: #{shown}")
    {:error, reason}
  end

  # A refusal keeps the vendor's own words (`Adapter.provider_turn`): the text
  # of every `refusal` part of the answer's messages, which `content` leaves out.
  defp refusal(output_items) do
    words =
      for %{"type" => "message", "content" => parts} when is_list(parts) <- output_items,
          %{"type" => "refusal", "refusal" => text} when is_binary(text) and text != "" <- parts,
          do: text

    if words == [], do: nil, else: Enum.join(words, " ")
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, []), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # Fast mode: the route asks for the fast tier with `speed: :fast`
  # (`RouteResolver`); `:standard` and no speed send no tier.
  defp service_tier(:fast), do: "fast"
  defp service_tier(speed) when speed in [:standard, nil], do: nil

  # The speed a call ran at, for its trace: what OpenAI reports in
  # `service_tier` when the route asked for the fast tier (GPT-5.6 and older
  # report `priority` for it; a request OpenAI ran at standard speed reports
  # `default`), `standard` for a route at standard speed, and nothing for a
  # route without fast mode or a call that did not complete.
  defp speed_ran(nil, _result), do: nil
  defp speed_ran(:standard, {:ok, _turn}), do: "standard"

  defp speed_ran(:fast, {:ok, %{service_tier: tier}}) when tier in ["fast", "priority"],
    do: "fast"

  defp speed_ran(:fast, {:ok, _turn}), do: "standard"
  defp speed_ran(_speed, {:error, _reason}), do: nil

  # The token map the shared provider emitter carries into the Opik llm span.
  # `:cached` is present only when the vendor reported it, so a span keeps "the
  # model read nothing from cache" distinguishable from "nobody measured" — the
  # difference between a cache-aware price and a ceiling estimate.
  defp telemetry_tokens(usage) do
    %{prompt: usage.prompt_tokens, completion: usage.completion_tokens}
    |> maybe_put(:cached, Map.get(usage, :cached_input_tokens))
  end

  defp text_field(opts) do
    case Keyword.get(opts, :text_format) do
      nil -> nil
      format -> %{format: format}
    end
  end

  defp fetch_bearer_token(opts) do
    cond do
      key = nonempty_string(Keyword.get(opts, :api_key)) ->
        {:ok, key}

      key = nonempty_string(Keyword.get(opts, :access_token)) ->
        {:ok, key}

      token_server = Keyword.get(opts, :token_server) ->
        bearer_from_token_server(token_server)

      true ->
        {:error,
         ProviderError.auth(
           :openai,
           :responses,
           "OpenAI.Responses requires :api_key, :access_token, or :token_server"
         )}
    end
  end

  defp bearer_from_token_server(token_server) do
    case TokenManager.get_token(token_server) do
      {:ok, token} ->
        {:ok, token}

      {:error, reason} ->
        {:error,
         ProviderError.auth(
           :openai,
           :responses,
           "OpenAI.Responses requires a bearer token: TokenManager returned #{inspect(reason)}"
         )}
    end
  end

  defp nonempty_string(value) when is_binary(value) and value != "", do: value
  defp nonempty_string(_), do: nil

  defp emit_telemetry(result, turn_state, duration_ms) do
    {status, tokens, output, tool_calls, error_metadata} =
      case result do
        {:ok, resp} ->
          {:ok, telemetry_tokens(resp.usage), Map.get(resp, :content), Map.get(resp, :tool_calls),
           %{}}

        {:error, reason} ->
          {:error, %{}, nil, nil, ProviderError.telemetry_metadata(reason)}
      end

    metadata =
      %{
        provider: :openai,
        adapter: :responses,
        model: turn_state.model,
        status: status,
        tokens: tokens,
        reasoning_effort: Map.get(turn_state, :reasoning_effort)
      }
      |> Map.merge(Map.get(turn_state, :request_metrics, %{}))
      |> Map.merge(error_metadata)
      |> maybe_put(:agent, Map.get(turn_state, :agent))
      |> maybe_put(:speed, speed_ran(Map.get(turn_state, :speed), result))

    ProviderTelemetry.emit_call(metadata, duration_ms,
      session_id: Map.get(turn_state, :session_id),
      parent_session: Map.get(turn_state, :parent_session),
      output: output,
      tool_calls: tool_calls
    )
  end
end
