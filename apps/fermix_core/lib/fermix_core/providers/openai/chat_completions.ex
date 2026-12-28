defmodule FermixCore.Providers.OpenAI.ChatCompletions do
  @moduledoc """
  OpenAI Chat Completions adapter.

  Posts to `<base_url>/chat/completions` with the standard `tools: [{type:
  "function", function: {...}}]` shape. Used for OpenAI-compatible
  providers and as the fallback for OpenAI models the Responses route
  doesn't claim.

  Because this adapter serves multiple providers, the owning provider atom
  is REQUIRED in opts (`provider:` — placed by `RouteResolver`) and is
  used for error attribution and telemetry. There is no `:openai` default:
  a missing opt is a bug at the resolver seam and fails loud (M12 §2.3).

  Continuation model: assistant messages carry `tool_calls`; results go
  back as `role: "tool"` messages keyed by `tool_call_id`. The same shape
  `Providers.OpenAI` has used since M1.

  `provider_state` carries only adapter-internal continuation data
  (messages history + capabilities). Opts (api_key, model, base_url) are
  re-passed by `AgentLoop` on every `continue/3` so secrets don't sit in
  per-turn state.
  """

  @behaviour FermixCore.Providers.Adapter

  alias FermixCore.Capabilities.Capability
  alias FermixCore.Net.HttpClient
  alias FermixCore.Net.TimeoutPolicy
  alias FermixCore.Providers.Adapter
  alias FermixCore.Providers.Error, as: ProviderError
  alias FermixCore.Providers.OpenAI.ResponsesShared
  alias FermixCore.Providers.ReasoningEffort
  alias FermixCore.Providers.ScreenshotRetention
  alias FermixCore.Providers.Telemetry, as: ProviderTelemetry
  alias FermixCore.Providers.ToolResultRetention
  alias FermixCore.Telemetry

  require Logger

  @default_base_url "https://api.openai.com/v1"
  @default_temperature 0.7

  @impl true
  def chat(messages, capabilities, opts) when is_list(messages) and is_list(capabilities) do
    request(messages, capabilities, opts)
  end

  # A `tool` message is text-only on every OpenAI-shaped surface, so a screenshot
  # cannot ride inside it. The replay-safe shape (no `previous_response_id` here):
  # the `tool` message keeps the call/result pairing and carries the text (or a
  # short placeholder when the image is the whole payload), then the image(s) ride
  # a SUBSEQUENT user turn — emitted after ALL tool messages so every tool_call is
  # paired before any user turn. State carries by full replay, so the image is
  # re-sent each turn (bounded by the screenshot-retention cap once it lands).
  @image_followup_label "Image returned by the preceding tool call:"
  @image_followup_placeholder "[image in the following message]"
  # Replaces a screenshot follow-up turn once it ages out of the retention window
  # (ScreenshotRetention). The image bytes drop and the textual trail stays — on
  # the PRECEDING tool message, which this marker is read right after — so the
  # marker has to void it: that text describes a picture in the present tense and
  # every such sentence is now a claim about something the model cannot see
  # (M42 §6.1).
  @image_followup_elided "[the image the preceding tool result describes was dropped to bound context: it is a record of a past look, not a current view, and no coordinate or id in it can be used]"

  @impl true
  def continue(
        %{messages: prior, assistant: assistant, capabilities: capabilities},
        tool_results,
        opts
      ) do
    tool_messages = Enum.map(tool_results, &tool_result_message/1)
    image_turns = tool_results |> Enum.filter(&has_images?/1) |> Enum.map(&image_user_message/1)

    history =
      ToolResultRetention.substitute(
        prior,
        Keyword.get(opts, :tool_result_substitutions, %{}),
        &tool_message_id/1,
        &replace_tool_message_content/2
      )

    next_messages =
      (history ++ [assistant] ++ tool_messages ++ image_turns)
      |> ScreenshotRetention.keep_last(
        Keyword.get(opts, :max_retained_screenshots),
        &screenshot_message?/1,
        &elide_screenshot_message/1
      )

    request(next_messages, capabilities, opts)
  end

  # In-loop compaction (IN_LOOP_CONTEXT_OVERFLOW.md §3.3): a replayed `tool`
  # message whose `tool_call_id` has an entry carries that text instead. History
  # only: the tool messages this call appends are the loop's to substitute.
  defp tool_message_id(%{role: "tool", tool_call_id: call_id}), do: call_id
  defp tool_message_id(_message), do: nil

  defp replace_tool_message_content(message, text), do: %{message | content: text}

  # A screenshot carrier is the dedicated follow-up user turn (labelled, carrying
  # `parts`) emitted after the tool messages — NOT an inbound user image
  # (those also carry `parts` but never this label), so user content is
  # left untouched.
  defp screenshot_message?(%{content: @image_followup_label, parts: [_ | _]}), do: true
  defp screenshot_message?(_), do: false

  defp elide_screenshot_message(message),
    do: message |> Map.delete(:parts) |> Map.put(:content, @image_followup_elided)

  defp tool_result_message(%{call_id: call_id, output: output} = result) do
    text = to_string(output)
    content = if text == "" and has_images?(result), do: @image_followup_placeholder, else: text
    %{role: "tool", tool_call_id: call_id, content: content}
  end

  defp image_user_message(%{images: images}) do
    %{role: "user", content: @image_followup_label, parts: images}
  end

  defp has_images?(%{images: [_ | _]}), do: true
  defp has_images?(_), do: false

  @impl true
  def to_provider_tools(capabilities) when is_list(capabilities) do
    {tools, duration_us} =
      Telemetry.timed_us(fn ->
        Enum.map(capabilities, fn %Capability{} = cap ->
          %{
            type: "function",
            function: %{
              name: cap.name,
              description: cap.description,
              parameters: cap.parameters
            }
          }
        end)
      end)

    emit_tool_schema_telemetry(tools, capabilities, duration_us)
    tools
  end

  @impl true
  def parse_tool_calls(%{"choices" => [%{"message" => %{"tool_calls" => calls}} | _]})
      when is_list(calls) do
    Enum.map(calls, &normalize_tool_call/1)
  end

  def parse_tool_calls(_), do: []

  @impl true
  def parse_response(body) when is_map(body) do
    {:ok, turn} = build_turn(body, body["model"] || "unknown", [], [])
    turn
  end

  @impl true
  def supports_streaming?, do: false

  defp request(messages, capabilities, opts) do
    provider = required_provider!(opts)

    with {:ok, api_key} <- fetch_api_key(provider, opts) do
      do_request(messages, capabilities, api_key, provider, opts)
    end
  end

  # The owning provider atom is mandatory: this adapter serves several
  # providers and attribution (errors, telemetry, Opik cost) must never
  # silently default to :openai (M12 §2.3-5).
  defp required_provider!(opts) do
    case Keyword.get(opts, :provider) do
      provider when is_atom(provider) and not is_nil(provider) ->
        provider

      other ->
        raise ArgumentError,
              "ChatCompletions requires a :provider atom in opts (set by RouteResolver), " <>
                "got: #{inspect(other)}"
    end
  end

  defp do_request(messages, capabilities, api_key, provider, opts) do
    model = Keyword.fetch!(opts, :model)
    temperature = Keyword.get(opts, :temperature, @default_temperature)
    base_url = Keyword.get(opts, :base_url, @default_base_url)
    response_format = Keyword.get(opts, :response_format)
    reasoning_effort = Keyword.get(opts, :reasoning_effort)
    correlation = Keyword.take(opts, [:agent, :session_id, :parent_session])
    {req_options, _opts} = Keyword.pop(opts, :req_options, [])

    # An explicit `temperature: nil` sends no sampling setting at all, so the
    # model's own default stands; leaving the opt out keeps the default above.
    # `max_output_tokens` caps the answer, as `max_tokens`, the field every
    # provider this adapter serves reads; without it nothing is capped.
    body =
      %{model: model, messages: format_messages(messages)}
      |> maybe_put(:temperature, temperature)
      |> Map.merge(provider_body(provider))
      |> Map.merge(conversation_body(provider, Keyword.get(opts, :conversation_ref)))
      |> maybe_put_tools(to_provider_tools(capabilities))
      |> maybe_put(:response_format, response_format)
      |> maybe_put(:max_tokens, Keyword.get(opts, :max_output_tokens))
      |> maybe_put_reasoning_effort(provider, reasoning_effort)
      |> maybe_put_pdf_engine(provider, messages)

    ctx = %{
      provider: provider,
      model: model,
      prior_messages: messages,
      capabilities: capabilities,
      correlation: correlation,
      reasoning_effort: reasoning_effort
    }

    post(base_url, api_key, body, req_options, ctx)
  end

  defp post(base_url, api_key, body, req_options, ctx) do
    start = System.monotonic_time(:millisecond)

    result =
      Req.new(
        url: "#{base_url}/chat/completions",
        method: :post,
        json: body,
        receive_timeout: TimeoutPolicy.receive_timeout_for(:llm_buffered),
        headers: auth_headers(api_key) ++ provider_headers(ctx.provider)
      )
      |> HttpClient.merge(req_options)
      |> HttpClient.request("#{ctx.provider} ChatCompletions")
      |> handle_response(ctx)

    duration_ms = System.monotonic_time(:millisecond) - start

    emit_telemetry(
      result,
      ctx.provider,
      ctx.model,
      ctx.reasoning_effort,
      duration_ms,
      ctx.correlation
    )

    result
  end

  # Effort only reaches this adapter for direct-OpenAI routes that fall to
  # ChatCompletions (non-`gpt-`/`o-` models or a custom base_url); effort-less
  # providers (openrouter/ollama) never stamp it. The level is already clamped
  # to the provider's range by `RoutingOverrides.apply_effort`, so `:omit`/`:ok`
  # are the only outcomes — an `:error` would be an upstream bug, not a wire value.
  defp maybe_put_reasoning_effort(body, _provider, nil), do: body

  defp maybe_put_reasoning_effort(body, provider, level) when is_atom(level) do
    case ReasoningEffort.to_provider(level, provider) do
      {:ok, wire} -> Map.put(body, :reasoning_effort, wire)
      :omit -> body
      {:error, _unsupported} -> body
    end
  end

  # A vendor's body reaches the log only for an agent whose content is not
  # withheld (`ProviderTelemetry.log_body/3`). An answer without `usage` is
  # one this adapter cannot read, as much as one without choices.
  defp handle_response({:ok, %Req.Response{status: 200, body: body}}, ctx) do
    with %{"choices" => [_ | _], "usage" => _usage} <- body,
         {:ok, turn} <- build_turn(body, ctx.model, ctx.prior_messages, ctx.capabilities) do
      {:ok, turn}
    else
      _unread ->
        shown = ProviderTelemetry.log_body(body, ctx.correlation[:agent], :unexpected_response)
        Logger.error("Unexpected #{ctx.provider} Chat Completions response: 200 - #{shown}")
        {:error, "Unexpected response format"}
    end
  end

  defp handle_response({:ok, %Req.Response{status: status, body: body}}, ctx) do
    if context_length_error?(ctx.provider, body) do
      {:error, :context_length_exceeded}
    else
      {:provider_error, %{kind: kind}} =
        error = ProviderError.api(ctx.provider, :chat_completions, status, body)

      shown = ProviderTelemetry.log_body(body, ctx.correlation[:agent], kind)
      Logger.error("#{ctx.provider} Chat Completions error: #{status} - #{shown}")
      {:error, error}
    end
  end

  defp handle_response({:error, %Req.TransportError{reason: reason}}, ctx) do
    Logger.error("#{ctx.provider} Chat Completions transport error: #{inspect(reason)}")
    {:error, ProviderError.transport(ctx.provider, :chat_completions, reason)}
  end

  defp handle_response({:error, reason}, ctx) do
    shown = ProviderTelemetry.log_body(reason, ctx.correlation[:agent], :request_failed)
    Logger.error("#{ctx.provider} Chat Completions request failed: #{shown}")
    {:error, reason}
  end

  # Vercel AI Gateway tries a model on several upstream providers, and `error`
  # carries the last attempt's words; each attempt's own are under
  # `providerMetadata.gateway.routing`. A prompt over Grok 4.7's window answered
  # "Bad Request" (Vertex, tried last) while xAI's attempt named the window
  # (M105 §11.8), so an overflow any attempt names is the turn's overflow.
  defp context_length_error?(:vercel, body) do
    ResponsesShared.context_length_error?(body) or
      Enum.any?(
        gateway_attempt_errors(body),
        &ResponsesShared.context_length_error?(%{"error" => %{"message" => &1}})
      )
  end

  defp context_length_error?(_provider, body), do: ResponsesShared.context_length_error?(body)

  defp gateway_attempt_errors(%{
         "providerMetadata" => %{"gateway" => %{"routing" => %{"modelAttempts" => attempts}}}
       })
       when is_list(attempts) do
    for %{"providerAttempts" => tries} when is_list(tries) <- attempts,
        %{"error" => words} when is_binary(words) <- tries,
        do: words
  end

  defp gateway_attempt_errors(_body), do: []

  defp build_turn(
         %{"choices" => [choice | _], "usage" => usage} = body,
         model,
         prior_messages,
         capabilities
       ) do
    message = choice["message"]

    with {:ok, text} <- answer_text(message["content"]) do
      raw_tool_calls = message["tool_calls"] || []
      normalized = Enum.map(raw_tool_calls, &normalize_tool_call/1)
      assistant_message = build_assistant_message(message, raw_tool_calls)

      # A refusal keeps the vendor's own words (`Adapter.provider_turn`).
      refusal =
        if is_binary(message["refusal"]) and message["refusal"] != "", do: message["refusal"]

      {:ok,
       %{
         content: text,
         tool_calls: normalized,
         provider_state: %{
           messages: prior_messages,
           assistant: assistant_message,
           capabilities: capabilities
         },
         usage: usage_map(usage),
         model: body["model"] || choice["model"] || model
       }
       |> maybe_put(:refusal, refusal)}
    end
  end

  # The answer's text, which `Adapter.provider_turn` holds a string. Mistral's
  # own API sends `content` as a list of parts: its reasoning (`thinking`)
  # before the answer (`text`), and citation markers (`reference`) between the
  # answer's text parts. The answer is the text parts, joined; the reasoning and
  # the markers are no part of it. Content of any other shape is no answer this
  # adapter reads (`:error`, the unexpected-response error).
  defp answer_text(nil), do: {:ok, ""}
  defp answer_text(text) when is_binary(text), do: {:ok, text}

  defp answer_text(parts) when is_list(parts) do
    if Enum.all?(parts, &answer_part?/1),
      do: {:ok, Enum.join(for(%{"type" => "text", "text" => text} <- parts, do: text))},
      else: :error
  end

  defp answer_text(_content), do: :error

  defp answer_part?(%{"type" => "text", "text" => text}), do: is_binary(text)
  defp answer_part?(%{"type" => "thinking"}), do: true
  defp answer_part?(%{"type" => "reference"}), do: true
  defp answer_part?(_part), do: false

  # `prompt_tokens_details.cached_tokens` is the cache-READ subset of
  # `prompt_tokens`, so it rides ALONGSIDE the totals rather than being
  # subtracted out: `prompt_tokens` keeps the meaning every existing consumer
  # already reads, and a pricing consumer subtracts to get the uncached
  # remainder. This surface publishes no cache-WRITE count, so none is emitted.
  defp usage_map(usage) do
    %{
      prompt_tokens: usage["prompt_tokens"] || 0,
      completion_tokens: usage["completion_tokens"] || 0,
      total_tokens: usage["total_tokens"] || 0
    }
    |> maybe_put(:cached_input_tokens, cached_input_tokens(usage))
  end

  defp cached_input_tokens(%{"prompt_tokens_details" => %{} = details}),
    do: cache_count!(Map.get(details, "cached_tokens"), "prompt_tokens_details.cached_tokens")

  defp cached_input_tokens(_usage), do: nil

  # Absent stays absent. A reported 0 means "the vendor cached nothing"; a
  # missing key means "the vendor reported nothing", and cache-aware pricing has
  # to tell those apart — so a count is never defaulted to 0. A present count
  # that is not a non-negative integer is a vendor-contract break, not a value to
  # quietly round off.
  defp cache_count!(nil, _field), do: nil
  defp cache_count!(value, _field) when is_integer(value) and value >= 0, do: value

  defp cache_count!(value, field) do
    raise ArgumentError, "#{field} must be a non-negative integer, got: #{inspect(value)}"
  end

  defp build_assistant_message(message, raw_tool_calls) do
    base = %{role: "assistant", content: message["content"] || ""}
    if raw_tool_calls == [], do: base, else: Map.put(base, :tool_calls, raw_tool_calls)
  end

  defp normalize_tool_call(%{"id" => id, "function" => %{"name" => name, "arguments" => args}}) do
    %{id: id, call_id: id, name: name, arguments: args}
  end

  defp format_messages(messages) do
    Enum.map(messages, fn msg ->
      tool_calls = Map.get(msg, :tool_calls)

      %{role: msg.role}
      |> put_content(Map.get(msg, :content), Map.get(msg, :parts, []), tool_calls)
      |> maybe_put_field(:tool_call_id, Map.get(msg, :tool_call_id))
      |> maybe_put_tool_calls(tool_calls)
    end)
  end

  # Inbound pictures and PDFs (M14, M67) → a multimodal content array (text +
  # image_url / file parts). Only user turns carry them; bytes ride as a base64
  # data URI. Checked first so the text-only clauses below stay byte-identical
  # when there are none.
  defp put_content(map, content, [_ | _] = parts, _calls) do
    text_part = %{type: "text", text: content || ""}
    Map.put(map, :content, [text_part | Enum.map(parts, &chat_image_part/1)])
  end

  # Mistral's strict validator 422s on empty-string `content` sent alongside
  # `tool_calls`; the cross-ecosystem fix (langchain #21196, litellm #13355,
  # vllm #38738) is to omit the `content` key in exactly that case. A real
  # preamble (non-empty content + tool_calls) is kept, and OpenAI/OpenRouter/
  # Ollama tolerate the omission — one wire shape valid on every provider.
  defp put_content(map, content, _no_images, calls)
       when is_list(calls) and calls != [] and content in [nil, ""],
       do: map

  defp put_content(map, content, _no_images, _calls), do: Map.put(map, :content, content || "")

  defp chat_image_part(%{type: :image, mime_type: mime, data: data})
       when is_binary(mime) and is_binary(data),
       do: %{type: "image_url", image_url: %{url: "data:#{mime};base64,#{Base.encode64(data)}"}}

  # A PDF rides as a `file` part with its name and a base64 data URL (M67).
  defp chat_image_part(%{type: :document, mime_type: "application/pdf", data: data} = part)
       when is_binary(data),
       do: %{
         type: "file",
         file: %{
           filename: Map.fetch!(part, :name),
           file_data: "data:application/pdf;base64,#{Base.encode64(data)}"
         }
       }

  defp chat_image_part(part),
    do:
      raise(
        ArgumentError,
        "unsupported image content part for Chat Completions encoder: #{inspect(part)}"
      )

  defp maybe_put_field(map, _key, nil), do: map
  defp maybe_put_field(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_tool_calls(map, nil), do: map
  defp maybe_put_tool_calls(map, []), do: map
  defp maybe_put_tool_calls(map, calls) when is_list(calls), do: Map.put(map, :tool_calls, calls)
  defp maybe_put_tool_calls(map, _invalid), do: map

  defp maybe_put_tools(body, []), do: body
  defp maybe_put_tools(body, tools) when is_list(tools), do: Map.put(body, :tools, tools)
  defp maybe_put(body, _key, nil), do: body
  defp maybe_put(body, key, value), do: Map.put(body, key, value)

  defp emit_tool_schema_telemetry(tools, capabilities, duration_us) do
    :telemetry.execute(
      [:fermix, :provider, :tool_schema],
      %{
        duration_us: duration_us,
        tools_count: length(tools),
        capabilities_count: length(capabilities)
      },
      %{adapter: :chat_completions}
    )
  end

  defp auth_headers(nil), do: []
  defp auth_headers(api_key), do: [{"authorization", "Bearer #{api_key}"}]

  # App-attribution headers (M12 §3.1, decision D3: static, not configurable).
  # Vercel AI Gateway reads the same two names OpenRouter does (M105 §9 D3).
  # Other providers add nothing.
  defp provider_headers(provider) when provider in [:openrouter, :vercel] do
    [{"http-referer", "https://fermix.sh"}, {"x-title", "Fermix"}]
  end

  defp provider_headers(_provider), do: []

  # The body twin of provider_headers/1 (M49 §3.2, static, not configurable).
  # Venice prepends its own system prompt beside the caller's unless told not
  # to, and its reasoning models return thinking inline in `content` unless told
  # to strip it — and this adapter reads `content` only, so without both fields
  # Fermix's prompt is not the prompt and thinking text reaches the user.
  defp provider_body(:venice) do
    %{venice_parameters: %{include_venice_system_prompt: false, strip_thinking_response: true}}
  end

  # Vercel AI Gateway caches a prompt prefix on Anthropic's models (and some
  # others) only when asked, and `caching: "auto"` makes the gateway place the
  # cache markers itself (M105 §3.2). By Vercel's documentation, nothing on
  # those models is cached without it.
  defp provider_body(:vercel), do: %{providerOptions: %{gateway: %{caching: "auto"}}}

  # OpenRouter caches a prompt on Anthropic's models only when asked: with this
  # marker at the request root it places the cache breakpoint itself and moves
  # it as the conversation grows. Measured on a Claude tool loop, no later step
  # read the cache without it and every one did with it (97% of their prompt);
  # a model whose host caches by itself reads as it did before.
  defp provider_body(:openrouter), do: %{cache_control: %{type: "ephemeral"}}

  # Other providers add nothing.
  defp provider_body(_provider), do: %{}

  # The conversation the caller names, under the provider's own name for one.
  # OpenRouter and Venice serve a model from several hosts, and a request reads
  # only the cache of the host it lands on: both keep the requests that carry
  # one name together. Measured on a tool loop: OpenRouter's later steps read
  # the cache 55 times in 56 with the name and 28 in 35 without, and Venice's
  # read 87% of their prompt with it and 78% without. Mistral reads the same
  # either way, so it is sent none.
  defp conversation_body(provider, ref) when is_binary(ref) and ref != "" do
    case provider do
      :openrouter -> %{session_id: ref}
      :venice -> %{prompt_cache_key: ref}
      _other -> %{}
    end
  end

  defp conversation_body(_provider, nil), do: %{}

  # OpenRouter parses a PDF with a paid OCR engine unless told otherwise (M67):
  # a request that carries one pins the model's own file reading, so no OCR runs
  # unasked. Added only then, so every other request stays byte-identical.
  defp maybe_put_pdf_engine(body, :openrouter, messages) do
    if Enum.any?(Adapter.content_parts(messages), &match?(%{type: :document}, &1)),
      do: Map.put(body, :plugins, [%{id: "file-parser", pdf: %{engine: "native"}}]),
      else: body
  end

  defp maybe_put_pdf_engine(body, _provider, _messages), do: body

  # Keyless providers (auth: :none, e.g. Ollama) demand no key and send no
  # authorization header — one explicit branch per configuration, not a
  # fallback (M12 §3.2 / Code Rule 12).
  defp fetch_api_key(provider, opts) do
    case {Keyword.get(opts, :auth), Keyword.get(opts, :api_key)} do
      {:none, _ignored} ->
        {:ok, nil}

      {_auth, key} when is_binary(key) and key != "" ->
        {:ok, key}

      _missing ->
        {:error,
         ProviderError.auth(
           provider,
           :chat_completions,
           "OpenAI.ChatCompletions.chat/3 requires :api_key"
         )}
    end
  end

  defp emit_telemetry(result, provider, model, reasoning_effort, duration_ms, correlation) do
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
        provider: provider,
        adapter: :chat_completions,
        model: model,
        status: status,
        tokens: tokens,
        reasoning_effort: reasoning_effort
      }
      |> Map.merge(error_metadata)
      |> maybe_put(:agent, Keyword.get(correlation, :agent))

    ProviderTelemetry.emit_call(metadata, duration_ms,
      session_id: Keyword.get(correlation, :session_id),
      parent_session: Keyword.get(correlation, :parent_session),
      output: output,
      tool_calls: tool_calls
    )
  end

  # The token map the shared provider emitter carries into the Opik llm span.
  # `:cached` is present only when the vendor reported it, so a span keeps
  # "no cache activity" distinguishable from "no cache reporting".
  defp telemetry_tokens(usage) do
    %{prompt: usage.prompt_tokens, completion: usage.completion_tokens}
    |> maybe_put(:cached, Map.get(usage, :cached_input_tokens))
  end
end
