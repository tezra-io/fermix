defmodule FermixCore.Providers.Anthropic.Messages do
  @moduledoc """
  Anthropic Messages adapter — `api.anthropic.com/v1/messages`.

  Two auth modes, selected by which adapter opts the route supplies
  (design doc §5.2; the resolver guarantees exclusivity, no fallbacks):

    * `:api_key` — `x-api-key` header.
    * `:oauth` (Claude Code / subscription) — bearer auth via
      `:access_token` or a token server + `:auth_profile`, plus Claude
      Code request emulation (§4): the OAuth beta/user-agent/`x-app`
      headers, the Claude Code identity block prepended to `system`, and
      `mcp_` tool-name prefixing on the wire (restored on parse). A 401 on
      a server-managed token refreshes once and retries once.

  Anthropic-specific shape notes:

    * Tools are `[%{name, description, input_schema}]` at the top level
      of the request — no `function` wrapper, schema field is
      `input_schema` not `parameters`.
    * Assistant turns use `content: [%{type: "text", ...} |
      %{type: "tool_use", id, name, input}]`. Tool results go back as a
      single user-role message of `[%{type: "tool_result", tool_use_id,
      content}]` blocks that must immediately follow the assistant turn
      that issued them. `id` and `tool_use_id` correlate the call.
    * `stop_reason` of `"tool_use"` signals the model wants tools run;
      `"end_turn"` (and `"refusal"`) are terminal.

  Continuation replays the full transcript: `provider_state` carries the
  request `messages`, the response's raw `assistant_content` blocks, plus
  `system`/`tools`/`capabilities`. `continue/3` appends the assistant turn
  and the tool results, posts again, and returns a new `provider_state`
  with the round folded in (design doc §5.3).

  Prompt caching (design doc §5.8): static `cache_control` breakpoints are
  applied at request-build time only — last system block, last tool, final
  block of the final message — so markers never accumulate across rounds
  (the API allows at most 4). Request messages are kept block-form so the
  prefix stays byte-stable and moving the breakpoint forward still hits
  the cached prefix.

  Non-streaming (design doc §5.1): `max_tokens` is required by the API and
  is clamped to a non-streaming-safe ceiling; larger generations are an
  SSE follow-up.
  """

  @behaviour FermixCore.Providers.Adapter

  alias FermixCore.Auth.TokenSupervisor
  alias FermixCore.Capabilities.Capability
  alias FermixCore.Net.HttpClient
  alias FermixCore.Net.TimeoutPolicy
  alias FermixCore.Providers.Error, as: ProviderError
  alias FermixCore.Providers.ModelCatalog
  alias FermixCore.Providers.ReasoningEffort
  alias FermixCore.Providers.ScreenshotRetention
  alias FermixCore.Providers.Telemetry, as: ProviderTelemetry
  alias FermixCore.Providers.ToolResultRetention

  require Logger

  @default_base_url "https://api.anthropic.com/v1"
  @anthropic_version "2023-06-01"
  # §5.1: non-streaming requests need a bounded output ceiling; the SSE
  # follow-up raises this toward ModelCatalog.max_output_tokens_for/2.
  # 16k (not 8k): adaptive thinking counts against max_tokens, so the ceiling
  # must leave room for deliberation ahead of the visible answer — sized to
  # what TimeoutPolicy's buffered window can actually deliver, not to the
  # model's 64k+ capability.
  @non_streaming_max_tokens 16_384
  @cache_control %{type: "ephemeral"}
  # Marker left in place of an older screenshot's image bytes once it falls
  # outside the retention window (ScreenshotRetention) — it keeps the textual
  # trail, so it has to VOID it: that text describes a picture in the present
  # tense ("this is what is really on screen", "coordinates are pixels in this
  # exact image") and, with the bytes gone, every one of those sentences is a
  # claim about something the model can no longer see (M42 §6.1).
  @screenshot_elided "[the image this text describes was dropped to bound context: it is a record of a past look, not a current view, and no coordinate or id in it can be used]"
  # Claude 4.7+ and the 5 generation reject sampling params
  # (temperature/top_p/top_k) with a 400 — §5.1.
  @no_sampling_substrings [
    "4-7",
    "4.7",
    "4-8",
    "4.8",
    "opus-5",
    "sonnet-5",
    "haiku-5",
    "fable",
    "mythos"
  ]
  # Claude 4.6+ models run WITHOUT thinking unless `thinking: {type: adaptive}`
  # is sent explicitly (reasoning_effort alone only calibrates token spend);
  # older models (haiku-4-5 and earlier) reject the adaptive type, so the
  # param is allowlist-gated — an unknown model gets today's no-thinking wire.
  # Opus 5 and Haiku 5.5 think by default, where the explicit adaptive type is
  # equivalent.
  @adaptive_thinking_substrings [
    "4-6",
    "4.6",
    "4-7",
    "4.7",
    "4-8",
    "4.8",
    "opus-5",
    "sonnet-5",
    "haiku-5",
    "fable",
    "mythos"
  ]
  @known_stop_reasons ["end_turn", "tool_use", "max_tokens", "stop_sequence", "refusal"]
  @context_length_markers [
    "prompt is too long",
    "context limit",
    "maximum context length",
    "too many tokens"
  ]
  # Claude Code emulation for subscription OAuth (design doc §4): headers,
  # identity system block, and MCP-shaped tool names are load-bearing for
  # subscription routing. Version is the Hermes-observed Claude Code
  # release; verify when bumping.
  @oauth_beta "claude-code-20250219,oauth-2025-04-20"
  @claude_code_system_prefix "You are Claude Code, Anthropic's official CLI for Claude."
  @claude_code_version "2.1.74"
  @oauth_user_agent "claude-cli/#{@claude_code_version} (external, cli)"
  @wire_tool_prefix "mcp_"

  @impl true
  def chat(messages, capabilities, opts)
      when is_list(messages) and messages != [] and is_list(capabilities) and is_list(opts) do
    {system, anthropic_messages} = split_system(messages)
    tools = to_provider_tools(capabilities)
    invariant = invariant_metrics(tools, capabilities)
    request(anthropic_messages, system, tools, capabilities, invariant, opts)
  end

  @impl true
  def continue(provider_state, tool_results, opts)
      when is_map(provider_state) and is_list(tool_results) and tool_results != [] and
             is_list(opts) do
    %{
      system: system,
      messages: messages,
      assistant_content: assistant_content,
      tools: tools,
      capabilities: capabilities
    } = provider_state

    # invariant_metrics is precomputed once per turn in the chat/continue path
    # and carried in provider_state; recompute here only if an isolated caller
    # built the state without it (identical value — memoization, not a fallback).
    invariant =
      Map.get(provider_state, :invariant_metrics) || invariant_metrics(tools, capabilities)

    round = [
      %{role: "assistant", content: assistant_content},
      %{role: "user", content: tool_result_blocks(tool_results)}
    ]

    history =
      substitute_tool_results(messages, Keyword.get(opts, :tool_result_substitutions, %{}))

    edited =
      (history ++ round)
      |> ScreenshotRetention.keep_last(
        Keyword.get(opts, :max_retained_screenshots),
        &screenshot_message?/1,
        &elide_screenshot_message/1
      )

    next_messages = strip_thinking_after_edit(messages ++ round, edited)
    request(next_messages, system, tools, capabilities, invariant, opts)
  end

  # Preserved thinking: a thinking block's signature binds every message before
  # it, and the API rejects a replayed block once that prefix changed (400 "bound
  # to a different conversation"). Substitution and screenshot elision rewrite
  # replayed history, so every thinking block after the first rewritten message
  # is stripped (its turn's text and tool_use blocks stay); blocks before it keep
  # their prefix and ride on. The stripped list becomes provider_state, so the
  # strip holds on every later round and blocks minted after it replay intact.
  defp strip_thinking_after_edit(replayed, edited) do
    case Enum.find_index(Enum.zip(replayed, edited), fn {before, now} -> before != now end) do
      nil ->
        edited

      first_edit ->
        {kept, rest} = Enum.split(edited, first_edit + 1)
        kept ++ Enum.map(rest, &strip_thinking/1)
    end
  end

  defp strip_thinking(%{role: "assistant", content: blocks} = message) when is_list(blocks),
    do: %{message | content: Enum.reject(blocks, &thinking_block?/1)}

  defp strip_thinking(message), do: message

  defp thinking_block?(%{"type" => type}), do: type in ["thinking", "redacted_thinking"]
  defp thinking_block?(_block), do: false

  # In-loop compaction (IN_LOOP_CONTEXT_OVERFLOW.md §3.3): a replayed
  # `tool_result` block whose `tool_use_id` has an entry carries that text
  # instead. History only: the results this call appends are the loop's to
  # substitute. Blocks are never added, dropped or reordered.
  defp substitute_tool_results(messages, substitutions) when is_map(substitutions),
    do: Enum.map(messages, &substitute_message(&1, substitutions))

  defp substitute_message(%{role: "user", content: blocks} = message, substitutions)
       when is_list(blocks) do
    substituted =
      ToolResultRetention.substitute(
        blocks,
        substitutions,
        &tool_result_id/1,
        &replace_tool_result_text/2
      )

    %{message | content: substituted}
  end

  defp substitute_message(message, _substitutions), do: message

  defp tool_result_id(%{type: "tool_result", tool_use_id: id}), do: id
  defp tool_result_id(_block), do: nil

  # A block-array result (text + images) keeps its non-text blocks; its text
  # blocks collapse into one leading text block carrying the substitution.
  defp replace_tool_result_text(%{content: content} = block, text) when is_binary(content),
    do: %{block | content: text}

  defp replace_tool_result_text(%{content: content} = block, text) when is_list(content) do
    kept = Enum.reject(content, &match?(%{type: "text"}, &1))
    %{block | content: [%{type: "text", text: text} | kept]}
  end

  # A screenshot carrier is a user message holding a `tool_result` block whose
  # content array contains image blocks (the reference computer-use shape).
  # Inbound user images ride the message content directly, never inside a
  # `tool_result`, so they are not matched and never elided.
  defp screenshot_message?(%{role: "user", content: blocks}) when is_list(blocks),
    do: Enum.any?(blocks, &tool_result_with_image?/1)

  defp screenshot_message?(_), do: false

  defp tool_result_with_image?(%{type: "tool_result", content: content}) when is_list(content),
    do: Enum.any?(content, &match?(%{type: "image"}, &1))

  defp tool_result_with_image?(_), do: false

  defp elide_screenshot_message(%{role: "user", content: blocks} = message),
    do: %{message | content: Enum.map(blocks, &elide_tool_result_images/1)}

  defp elide_tool_result_images(%{type: "tool_result", content: content} = block)
       when is_list(content) do
    text =
      content |> Enum.filter(&match?(%{type: "text"}, &1)) |> Enum.map_join(" ", & &1.text)

    marker = String.trim("#{text} #{@screenshot_elided}")
    %{block | content: marker}
  end

  defp elide_tool_result_images(block), do: block

  @impl true
  def to_provider_tools([]), do: []

  def to_provider_tools(capabilities) when is_list(capabilities) do
    Enum.map(capabilities, fn %Capability{} = cap ->
      %{
        name: cap.name,
        description: cap.description,
        input_schema: cap.parameters
      }
    end)
  end

  @impl true
  def parse_tool_calls(%{"content" => blocks}) when is_list(blocks) do
    Enum.flat_map(blocks, &normalize_tool_use/1)
  end

  def parse_tool_calls(_), do: []

  @impl true
  def parse_response(body) when is_map(body) do
    blocks = Map.get(body, "content", [])

    %{
      content: extract_text(blocks),
      tool_calls: Enum.flat_map(blocks, &normalize_tool_use/1),
      provider_state: %{stop_reason: Map.get(body, "stop_reason"), content: blocks},
      usage: parse_usage(body),
      model: Map.get(body, "model", "unknown")
    }
  end

  @impl true
  def supports_streaming?, do: false

  # --- request build ---

  defp request(messages, system, tools, capabilities, invariant, opts) do
    {req_options, opts} = Keyword.pop(opts, :req_options, [])

    with {:ok, auth} <- resolve_auth(opts) do
      do_request(messages, system, tools, capabilities, invariant, auth, req_options, opts)
    end
  end

  defp do_request(messages, system, tools, capabilities, invariant, auth, req_options, opts) do
    mode = auth_mode(auth)
    model = Keyword.fetch!(opts, :model)
    base_url = Keyword.get(opts, :base_url, @default_base_url)

    body =
      %{
        model: model,
        max_tokens: resolve_max_tokens(model, opts),
        messages: cache_final_message(messages)
      }
      |> maybe_put(:system, system_blocks(system, mode))
      |> maybe_put(:tools, tools |> wire_tools(mode) |> cache_final_tool())
      |> maybe_put(:temperature, resolve_temperature(model, opts))
      |> maybe_put(:thinking, thinking_config(model, opts))
      |> maybe_put(
        :output_config,
        output_config(Keyword.get(opts, :reasoning_effort), Keyword.get(opts, :output_format))
      )
      |> maybe_put(:speed, wire_speed(Keyword.get(opts, :speed)))

    turn_state = %{
      model: model,
      auth_mode: mode,
      reasoning_effort: Keyword.get(opts, :reasoning_effort),
      speed: Keyword.get(opts, :speed),
      system: system,
      messages: messages,
      tools: tools,
      capabilities: capabilities,
      agent: Keyword.get(opts, :agent),
      session_id: Keyword.get(opts, :session_id),
      parent_session: Keyword.get(opts, :parent_session),
      invariant_metrics: invariant,
      request_metrics: Map.merge(input_metrics(messages, system), invariant)
    }

    post(base_url, auth, body, req_options, turn_state)
  end

  # Mode is decided by which credential opts the route supplied; the
  # resolver guarantees exclusivity (api_key never reaches an oauth route).
  defp resolve_auth(opts) do
    api_key = nonempty_string(Keyword.get(opts, :api_key))
    access_token = nonempty_string(Keyword.get(opts, :access_token))
    auth_profile = Keyword.get(opts, :auth_profile)

    cond do
      api_key ->
        {:ok, {:api_key, api_key}}

      access_token ->
        {:ok, {:oauth_static, access_token}}

      is_binary(auth_profile) ->
        {:ok, {:oauth_server, Keyword.get(opts, :token_server, TokenSupervisor), auth_profile}}

      true ->
        {:error,
         ProviderError.auth(
           :anthropic,
           :messages,
           "Anthropic.Messages requires :api_key, :access_token, or :auth_profile"
         )}
    end
  end

  defp auth_mode({:api_key, _key}), do: :api_key
  defp auth_mode(_auth), do: :oauth

  defp nonempty_string(value) when is_binary(value) and value != "", do: value
  defp nonempty_string(_value), do: nil

  defp split_system(messages) do
    {system_messages, rest} = Enum.split_while(messages, &(&1.role == "system"))

    if rest == [] do
      raise ArgumentError, "Anthropic.Messages requires at least one non-system message"
    end

    system =
      case system_messages do
        [] -> nil
        parts -> Enum.map_join(parts, "\n\n", & &1.content)
      end

    {system, Enum.map(rest, &to_block_message/1)}
  end

  # Block-form keeps the message shape byte-stable across rounds, so moving
  # the cache breakpoint forward still hits the previously cached prefix.
  defp to_block_message(%{role: "assistant", content: content}),
    do: %{role: "assistant", content: [%{type: "text", text: content || ""}]}

  # Fail loud instead of silently rewriting an instruction into a user turn
  # (Code Rule #6) — only a leading system run maps to the `system` field.
  defp to_block_message(%{role: "system"}) do
    raise ArgumentError, "Anthropic.Messages requires system messages to lead the transcript"
  end

  defp to_block_message(%{content: content} = message) do
    image_blocks = anthropic_image_blocks(message)
    %{role: "user", content: anthropic_text_blocks(content || "", image_blocks) ++ image_blocks}
  end

  # Anthropic rejects empty text content blocks, so a captionless image-only turn
  # must send only its image block(s). A non-empty caption keeps its text block,
  # so a text-only turn stays `[%{type: "text", ...}]` — byte-stable for the cache.
  defp anthropic_text_blocks("", [_ | _]), do: []
  defp anthropic_text_blocks(content, _image_blocks), do: [%{type: "text", text: content}]

  # Inbound pictures and PDFs (M14, M67) ride the user message's `parts`; append
  # them after the text block. Text-only turns produce `[%{type: "text", ...}]`
  # unchanged, keeping the cached prefix byte-stable.
  defp anthropic_image_blocks(message) do
    message
    |> Map.get(:parts, [])
    |> Enum.map(&anthropic_image_block/1)
  end

  defp anthropic_image_block(%{type: :image, mime_type: mime, data: data})
       when is_binary(mime) and is_binary(data),
       do: %{
         type: "image",
         source: %{type: "base64", media_type: mime, data: Base.encode64(data)}
       }

  defp anthropic_image_block(%{type: :document, mime_type: "application/pdf", data: data})
       when is_binary(data),
       do: %{
         type: "document",
         source: %{type: "base64", media_type: "application/pdf", data: Base.encode64(data)}
       }

  defp anthropic_image_block(part),
    do:
      raise(
        ArgumentError,
        "unsupported image content part for Anthropic encoder: #{inspect(part)}"
      )

  defp tool_result_blocks(tool_results) do
    Enum.map(tool_results, fn %{call_id: call_id} = result ->
      %{type: "tool_result", tool_use_id: call_id, content: tool_result_content(result)}
    end)
  end

  # Text-only results stay a plain string — byte-identical to pre-image behavior,
  # so the cached prefix is unaffected. A result carrying images (e.g. a
  # screenshot) becomes a content-block array: the text block (omitted when empty,
  # since Anthropic rejects empty text) then the image blocks — the reference
  # computer-use `tool_result` shape, reusing the inbound-image encoders.
  defp tool_result_content(%{output: output, images: [_ | _] = images}) do
    text = to_string(output)
    anthropic_text_blocks(text, images) ++ Enum.map(images, &anthropic_image_block/1)
  end

  defp tool_result_content(%{output: output}), do: to_string(output)

  defp system_blocks(nil, :api_key), do: nil

  defp system_blocks(system, :api_key) when is_binary(system),
    do: cache_last_block([%{type: "text", text: system}])

  # Subscription requests must look like Claude Code (§4): identity block
  # first; the cache breakpoint stays on the last block.
  defp system_blocks(nil, :oauth),
    do: cache_last_block([%{type: "text", text: @claude_code_system_prefix}])

  defp system_blocks(system, :oauth) when is_binary(system) do
    cache_last_block([
      %{type: "text", text: @claude_code_system_prefix},
      %{type: "text", text: system}
    ])
  end

  defp wire_tools(tools, :api_key), do: tools

  # MCP-shaped tool names for subscription routing (§4); names already
  # carrying the prefix (Fermix MCP capabilities) stay as-is. Prefixing can
  # collide (`shell` vs a capability literally named `mcp_shell`) — fail
  # loud instead of shipping duplicate wire names / ambiguous restores.
  defp wire_tools(tools, :oauth) do
    wired = Enum.map(tools, fn tool -> %{tool | name: wire_tool_name(tool.name)} end)
    assert_unique_wire_names!(wired)
    wired
  end

  defp assert_unique_wire_names!(tools) do
    names = Enum.map(tools, & &1.name)
    duplicates = Enum.uniq(names -- Enum.uniq(names))

    if duplicates != [] do
      raise ArgumentError,
            "Anthropic OAuth tool-name prefixing collided on #{inspect(duplicates)}; " <>
              "rename the conflicting capability"
    end
  end

  defp wire_tool_name(@wire_tool_prefix <> _rest = name), do: name
  defp wire_tool_name(name), do: @wire_tool_prefix <> name

  defp cache_final_tool([]), do: []

  defp cache_final_tool(tools),
    do: List.update_at(tools, -1, &Map.put(&1, :cache_control, @cache_control))

  defp cache_final_message(messages) do
    List.update_at(messages, -1, fn %{content: blocks} = message when is_list(blocks) ->
      %{message | content: cache_last_block(blocks)}
    end)
  end

  defp cache_last_block(blocks),
    do: List.update_at(blocks, -1, &Map.put(&1, :cache_control, @cache_control))

  defp resolve_max_tokens(model, opts) do
    case Keyword.get(opts, :max_tokens) do
      nil ->
        min(ModelCatalog.max_output_tokens_for(:anthropic, model), @non_streaming_max_tokens)

      max_tokens when is_integer(max_tokens) and max_tokens > 0 ->
        max_tokens
    end
  end

  defp resolve_temperature(model, opts) do
    case Keyword.get(opts, :temperature) do
      nil -> nil
      temperature -> unless forbids_sampling?(model), do: temperature
    end
  end

  defp forbids_sampling?(model),
    do: Enum.any?(@no_sampling_substrings, &String.contains?(model, &1))

  # Adaptive thinking rides every request on supported models (the model itself
  # decides when and how much to deliberate; reasoning_effort calibrates it).
  # Response `thinking` blocks are replayed verbatim through provider_state's
  # assistant_content in continue/3, so tool loops keep their signatures intact
  # until a history edit invalidates them (strip_thinking_after_edit/2).
  # A caller that caps its output tightly (the cue filter) passes
  # `thinking: :off`, because thinking counts against `max_tokens`.
  defp thinking_config(model, opts) do
    if Keyword.get(opts, :thinking) != :off and
         Enum.any?(@adaptive_thinking_substrings, &String.contains?(model, &1)) do
      %{type: "adaptive"}
    end
  end

  # `output_config` holds the effort and, for a caller that binds the answer to
  # a JSON schema, its `format` (the `output_format` opt, `%{type:
  # "json_schema", schema: schema}`, sent as given). Neither => no field.
  defp output_config(effort, format) do
    case effort |> effort_config() |> maybe_put(:format, format) do
      config when map_size(config) == 0 -> nil
      config -> config
    end
  end

  # Maps the canonical effort level to Anthropic's `output_config.effort` wire
  # value (low/medium/high/xhigh/max — no `:none`, the floor is `:low`). nil =>
  # omit the field and let Anthropic apply its own default (high). Per-model
  # support (e.g. xhigh is Opus-only) is enforced by the API's 400, not
  # here (ReasoningEffort moduledoc).
  defp effort_config(nil), do: %{}

  defp effort_config(effort) do
    case ReasoningEffort.parse(effort) do
      {:ok, level} -> effort_config_for_level(level)
      :error -> raise ArgumentError, "invalid reasoning_effort: #{inspect(effort)}"
    end
  end

  defp effort_config_for_level(level) do
    case ReasoningEffort.to_provider(level, :anthropic) do
      :omit ->
        %{}

      {:ok, value} ->
        %{effort: value}

      {:error, {:unsupported, lvl, prov}} ->
        raise ArgumentError, "reasoning_effort #{lvl} is not supported by #{prov}"
    end
  end

  # --- transport + response handling ---

  # Telemetry is emitted exactly once per logical call (Codex precedent) —
  # a refreshed 401 must not leave a phantom error event in the trace.
  defp post(base_url, auth, body, req_options, turn_state) do
    start = System.monotonic_time(:millisecond)
    {result, request_id} = attempt_with_retry(base_url, auth, body, req_options, turn_state)
    duration_ms = System.monotonic_time(:millisecond) - start
    emit_telemetry(result, turn_state, duration_ms, request_id)
    result
  end

  # One bound retry: a 401 on a server-managed token refreshes once and
  # reposts with the refreshed bearer (design doc §12, Anthropic OAuth #6).
  defp attempt_with_retry(base_url, auth, body, req_options, turn_state) do
    {result, request_id} = attempt(base_url, auth, body, req_options, turn_state)

    case {result, auth} do
      {{:error, {:provider_error, %{status: 401}}}, {:oauth_server, server, profile}} ->
        case server.refresh(profile) do
          {:ok, fresh_token} ->
            {retry_result, retry_id} =
              attempt(base_url, {:oauth_static, fresh_token}, body, req_options, turn_state)

            {tag_auth_mode(retry_result, auth), retry_id}

          {:error, reason} ->
            Logger.warning("Anthropic Messages token refresh failed: #{inspect(reason)}")
            {tag_auth_mode(result, auth), request_id}
        end

      _other ->
        {tag_auth_mode(result, auth), request_id}
    end
  end

  defp attempt(base_url, auth, body, req_options, turn_state) do
    case current_credential(auth) do
      {:error, _reason} = error -> {error, nil}
      credential -> do_attempt(base_url, credential, body, req_options, turn_state)
    end
  end

  defp do_attempt(base_url, credential, body, req_options, turn_state) do
    raw =
      Req.new(
        url: "#{base_url}/messages",
        method: :post,
        json: body,
        receive_timeout: TimeoutPolicy.receive_timeout_for(:llm_buffered),
        headers: request_headers(credential)
      )
      |> HttpClient.merge(req_options)
      |> HttpClient.request("Anthropic Messages")

    {handle_response(raw, turn_state), request_id(raw)}
  end

  defp request_headers({:api_key, key}) do
    [
      {"x-api-key", key},
      {"anthropic-version", @anthropic_version},
      {"content-type", "application/json"}
    ]
  end

  defp request_headers({:oauth, token}) do
    [
      {"authorization", "Bearer " <> token},
      {"anthropic-version", @anthropic_version},
      {"anthropic-beta", @oauth_beta},
      {"user-agent", @oauth_user_agent},
      {"x-app", "cli"},
      {"content-type", "application/json"}
    ]
  end

  defp current_credential({:api_key, key}), do: {:api_key, key}
  defp current_credential({:oauth_static, token}), do: {:oauth, token}

  defp current_credential({:oauth_server, server, profile}) do
    case server.get_token(profile) do
      {:ok, token} ->
        {:oauth, token}

      {:error, reason} ->
        {:error,
         ProviderError.auth(
           :anthropic,
           :messages,
           "Anthropic.Messages requires a bearer token: token server returned #{inspect(reason)}"
         )}
    end
  end

  # The auth mode is part of the error identity so channel replies can
  # distinguish "check the API key" from "reconnect the subscription".
  defp tag_auth_mode({:error, {:provider_error, error}}, auth),
    do: {:error, {:provider_error, Map.put(error, :auth_mode, auth_mode(auth))}}

  defp tag_auth_mode(result, _auth), do: result

  defp handle_response({:ok, %Req.Response{status: 200, body: body}}, turn_state)
       when is_map(body) do
    build_turn(body, turn_state)
  end

  # A vendor's body reaches the log only for an agent whose content is not
  # withheld (`ProviderTelemetry.log_body/3`).
  defp handle_response({:ok, %Req.Response{status: status, body: body}}, turn_state) do
    if context_length_error?(status, body) do
      {:error, :context_length_exceeded}
    else
      {:provider_error, %{kind: kind}} =
        error = ProviderError.api(:anthropic, :messages, status, body)

      shown = ProviderTelemetry.log_body(body, turn_state.agent, kind)
      Logger.error("Anthropic Messages API error: #{status} - #{shown}")
      {:error, error}
    end
  end

  defp handle_response({:error, %Req.TransportError{reason: reason}}, _turn_state) do
    Logger.error("Anthropic Messages transport error: #{inspect(reason)}")
    {:error, ProviderError.transport(:anthropic, :messages, reason)}
  end

  defp handle_response({:error, reason}, turn_state) do
    shown = ProviderTelemetry.log_body(reason, turn_state.agent, :request_failed)
    Logger.error("Anthropic Messages request failed: #{shown}")
    {:error, reason}
  end

  defp build_turn(body, turn_state) do
    blocks = Map.get(body, "content", [])
    stop_reason = Map.get(body, "stop_reason")
    log_unknown_stop_reason(stop_reason)

    tool_calls =
      blocks
      |> Enum.flat_map(&normalize_tool_use/1)
      |> restore_tool_names(turn_state)

    content = extract_text(blocks)

    {:ok,
     %{
       content: content,
       tool_calls: tool_calls,
       provider_state: %{
         system: turn_state.system,
         messages: turn_state.messages,
         assistant_content: blocks,
         tools: turn_state.tools,
         capabilities: turn_state.capabilities,
         invariant_metrics: turn_state.invariant_metrics,
         stop_reason: stop_reason
       },
       usage: parse_usage(body),
       reported_speed: get_in(body, ["usage", "speed"]),
       model: Map.get(body, "model") || turn_state.model
     }
     |> maybe_put(:refusal, refusal_words(body, content))}
  end

  # A refusal keeps the vendor's own words (`Adapter.provider_turn`): the
  # classifier's explanation, else what the model wrote, else the category,
  # else the stop reason itself.
  defp refusal_words(%{"stop_reason" => "refusal"} = body, content) do
    details =
      case Map.get(body, "stop_details") do
        %{} = details -> details
        _none -> %{}
      end

    Enum.find(
      [details["explanation"], content, details["category"]],
      "refusal",
      &nonempty_string/1
    )
  end

  defp refusal_words(_body, _content), do: nil

  # OAuth tool_use blocks come back with wire (mcp_-prefixed) names; map
  # them back to Fermix capability names so the loop can execute them.
  # Unknown names pass through untouched — the loop fails loud on those.
  defp restore_tool_names(tool_calls, %{auth_mode: :oauth, capabilities: capabilities}) do
    mapping =
      Map.new(capabilities, fn %Capability{name: name} -> {wire_tool_name(name), name} end)

    Enum.map(tool_calls, fn call -> %{call | name: Map.get(mapping, call.name, call.name)} end)
  end

  defp restore_tool_names(tool_calls, _turn_state), do: tool_calls

  defp log_unknown_stop_reason(stop_reason)
       when stop_reason in @known_stop_reasons or is_nil(stop_reason),
       do: :ok

  defp log_unknown_stop_reason(stop_reason) do
    Logger.warning("Anthropic Messages returned unknown stop_reason: #{inspect(stop_reason)}")
  end

  # §5.4: prompt = input + cache writes + cache reads; Anthropic sends no total.
  # The two cache counts ALSO ride alongside as their own keys: `prompt_tokens`
  # keeps its blended meaning (every existing consumer's arithmetic is
  # untouched) and a pricing consumer subtracts to recover the uncached
  # remainder. Fermix sets ephemeral cache breakpoints on every call, so these
  # are most of the input — and Opik's auto-cost ignores them entirely, which
  # makes this the only record a cache-aware price can be computed from.
  defp parse_usage(body) do
    usage = Map.get(body, "usage", %{})
    cache_read = cache_count!(usage["cache_read_input_tokens"], "cache_read_input_tokens")

    cache_write =
      cache_count!(usage["cache_creation_input_tokens"], "cache_creation_input_tokens")

    prompt = int(usage["input_tokens"]) + int(cache_write) + int(cache_read)
    completion = int(usage["output_tokens"])

    %{prompt_tokens: prompt, completion_tokens: completion, total_tokens: prompt + completion}
    |> maybe_put(:cached_input_tokens, cache_read)
    |> maybe_put(:cache_creation_input_tokens, cache_write)
  end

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

  defp int(value) when is_integer(value) and value >= 0, do: value
  defp int(_value), do: 0

  defp request_id({:ok, %Req.Response{} = response}) do
    case Req.Response.get_header(response, "request-id") do
      [id | _rest] -> id
      [] -> nil
    end
  end

  defp request_id(_raw), do: nil

  # Token overflow only: Anthropic signals it as 400 invalid_request_error
  # with a "prompt is too long"-style message. 413/request_too_large is the
  # raw 32 MB byte limit — a different failure with a different remedy — so we
  # gate on the 400 status and let any other status keep its provider error.
  defp context_length_error?(400, body) do
    case anthropic_error(body) do
      %{"message" => message} when is_binary(message) -> context_length_message?(message)
      _other -> false
    end
  end

  defp context_length_error?(_status, _body), do: false

  defp anthropic_error(body) when is_map(body), do: Map.get(body, "error")

  defp anthropic_error(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => error}} -> error
      _not_json -> nil
    end
  end

  defp anthropic_error(_body), do: nil

  defp context_length_message?(message) do
    downcased = String.downcase(message)
    Enum.any?(@context_length_markers, &String.contains?(downcased, &1))
  end

  # --- telemetry ---

  defp emit_telemetry(result, turn_state, duration_ms, request_id) do
    {status, tokens, stop_reason, output, tool_calls, error_metadata} =
      case result do
        {:ok, turn} ->
          {:ok, telemetry_tokens(turn.usage), turn.provider_state.stop_reason, turn.content,
           turn.tool_calls, %{}}

        {:error, reason} ->
          {:error, %{}, nil, nil, nil, ProviderError.telemetry_metadata(reason)}
      end

    metadata =
      %{
        provider: :anthropic,
        adapter: :messages,
        auth_mode: turn_state.auth_mode,
        model: turn_state.model,
        status: status,
        tokens: tokens,
        # The configured effort sent as `output_config.effort` (or nil when
        # unset → Anthropic's own default), kept uniform across adapters.
        reasoning_effort: turn_state.reasoning_effort
      }
      |> Map.merge(turn_state.request_metrics)
      |> Map.merge(error_metadata)
      |> maybe_put(:stop_reason, stop_reason)
      |> maybe_put(:request_id, request_id)
      |> maybe_put(:agent, turn_state.agent)
      |> maybe_put(:speed, speed_ran(turn_state.speed, result))

    ProviderTelemetry.emit_call(metadata, duration_ms,
      session_id: turn_state.session_id,
      parent_session: turn_state.parent_session,
      output: output,
      tool_calls: tool_calls
    )
  end

  # Per-call fields: messages/system grow each turn, so they are recomputed
  # on every provider call.
  defp input_metrics(messages, system) do
    %{
      input_items: length(messages),
      input_bytes: encoded_size(messages),
      instructions_bytes: if(is_binary(system), do: byte_size(system), else: 0)
    }
  end

  # Turn-invariant fields: tools/capabilities do not change across the loop, so
  # `encoded_size(tools)` runs once on the initial call and is carried through
  # `provider_state`/`turn_state` into every continuation.
  defp invariant_metrics(tools, capabilities) do
    %{
      tools_count: length(tools),
      tools_bytes: encoded_size(tools),
      capabilities_count: length(capabilities)
    }
  end

  defp encoded_size(value), do: value |> Jason.encode_to_iodata!() |> IO.iodata_length()

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, []), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # Fast mode: the route asks for it with `speed: :fast` (`RouteResolver`);
  # `:standard` and no speed send no field.
  defp wire_speed(:fast), do: "fast"
  defp wire_speed(speed) when speed in [:standard, nil], do: nil

  # The speed a call ran at, for its trace: what Anthropic reports in
  # `usage.speed` when the route asked for fast mode (a reply without it ran at
  # standard speed), `standard` for a route at standard speed, and nothing for
  # a route without fast mode or a call that did not complete.
  defp speed_ran(nil, _result), do: nil
  defp speed_ran(:standard, {:ok, _turn}), do: "standard"
  defp speed_ran(:fast, {:ok, %{reported_speed: "fast"}}), do: "fast"
  defp speed_ran(:fast, {:ok, _turn}), do: "standard"
  defp speed_ran(_speed, {:error, _reason}), do: nil

  # The token map the shared provider emitter carries into the Opik llm span.
  # `:cached`/`:cache_write` are present only when Anthropic reported them, so a
  # span keeps "no cache activity" distinguishable from "no cache reporting".
  defp telemetry_tokens(usage) do
    %{prompt: usage.prompt_tokens, completion: usage.completion_tokens}
    |> maybe_put(:cached, Map.get(usage, :cached_input_tokens))
    |> maybe_put(:cache_write, Map.get(usage, :cache_creation_input_tokens))
  end

  defp normalize_tool_use(%{"type" => "tool_use", "id" => id, "name" => name, "input" => input}) do
    [%{id: id, call_id: id, name: name, arguments: input}]
  end

  defp normalize_tool_use(_), do: []

  defp extract_text(blocks) do
    blocks
    |> Enum.flat_map(fn
      %{"type" => "text", "text" => t} when is_binary(t) -> [t]
      _ -> []
    end)
    |> Enum.join("")
  end
end
