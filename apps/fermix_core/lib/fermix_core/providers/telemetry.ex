defmodule FermixCore.Providers.Telemetry do
  @moduledoc """
  The single emitter for `[:fermix, :provider, :call]` telemetry.

  Every provider adapter (OpenAI chat/responses, Codex, Anthropic) routes its
  LLM-call event through here. The provider supplies the call-specific metadata
  (`:provider`, `:model`, `:status`, `:tokens`, `:agent`, ...); this module folds
  in correlation identifiers (`session_id`, `parent_session`) from the adapter
  opts so the call can be attributed to its run, and — when content capture is
  enabled — a bounded preview of the call's `:input`/`:output` plus `:tool_calls`.

  Downstream, `:provider` + `:model` + `:tokens` are exactly what Opik needs to
  auto-compute USD cost, so no cost is calculated here.
  """

  alias FermixCore.Telemetry

  # The agents whose call content no trace or export keeps (`content_withheld/0`).
  @content_withheld [
    "computer_history_summarizer",
    "code_dictation",
    "code_brief",
    "code_brief_reply",
    "window_planner"
  ]

  @type opt ::
          {:session_id, String.t() | nil}
          | {:parent_session, String.t() | nil}
          | {:input, term()}
          | {:output, term()}
          | {:tool_calls, [term()] | nil}

  @doc """
  Emit a provider-failover transition event. One event per failover —
  `from_*`/`to_*` name the routes, `reason_kind` the Error kind that made the
  attempt eligible. Per-attempt details stay on the normal `:call` events.
  """
  @spec emit_failover(map()) :: :ok
  def emit_failover(metadata) when is_map(metadata) do
    :telemetry.execute([:fermix, :provider, :failover], %{count: 1}, metadata)
  end

  @doc """
  The agents whose call content is never captured, whatever `capture_content`
  says (M97 D10): computer history's summary call
  (`ComputerHistory.Summarizer.summarizer_agent/0`), whose input is the owner's
  raw activity, and the window planner's call (`ComputerTask.Planner.agent/0`,
  M119), whose input is the owner's instruction and a window's control names
  and whose output is a plan over them.
  """
  @spec content_withheld() :: [String.t()]
  def content_withheld, do: @content_withheld

  @doc """
  What an adapter's log line, and a provider-call event's `:error`
  (`emit_call/3`), show of a vendor's reply `body` (or of why a request
  failed) for `agent`: the body itself, or for an agent whose content is
  withheld (`content_withheld/0`) only the error's `kind`, since a vendor's
  error can echo the request word for word.
  """
  @spec log_body(term(), String.t() | nil, atom()) :: String.t()
  def log_body(_body, agent, kind) when agent in @content_withheld and is_atom(kind),
    do: "#{kind} (body withheld)"

  def log_body(body, _agent, kind) when is_atom(kind), do: inspect(body)

  @doc "Emit a provider-call event from already-built `metadata`."
  @spec emit_call(map(), non_neg_integer(), [opt()]) :: :ok
  def emit_call(metadata, duration_ms, opts \\ [])
      when is_map(metadata) and is_integer(duration_ms) and duration_ms >= 0 and is_list(opts) do
    metadata =
      metadata
      |> Map.merge(Telemetry.correlation_from_opts(opts))
      |> maybe_put_content(opts)

    :telemetry.execute([:fermix, :provider, :call], %{duration_ms: duration_ms}, metadata)
  end

  # M97 D10: a computer-history summary call carries the owner's raw activity in
  # and a note about it out; a trace file or an Opik export holding that would be
  # a second raw store, on a server most of all. So its content is never kept,
  # whatever `capture_content` says: the call stays one event with its sizes,
  # tokens and timing, marked as withheld, and its error text names only the
  # error's kind, since a vendor's error can echo the request.
  defp maybe_put_content(%{agent: agent} = metadata, _opts) when agent in @content_withheld do
    metadata
    |> Map.put(:content_withheld, true)
    |> withhold_error(agent)
  end

  defp maybe_put_content(metadata, opts) do
    if Telemetry.capture_content?() do
      metadata
      |> put_preview(:input, Keyword.get(opts, :input))
      |> put_preview(:output, Keyword.get(opts, :output))
      |> put_tool_calls(Keyword.get(opts, :tool_calls))
    else
      metadata
    end
  end

  defp withhold_error(%{error: error} = metadata, agent),
    do: %{metadata | error: log_body(error, agent, Map.fetch!(metadata, :error_kind))}

  defp withhold_error(metadata, _agent), do: metadata

  defp put_preview(metadata, key, value) do
    case Telemetry.preview(value) do
      nil -> metadata
      preview -> Map.put(metadata, key, preview)
    end
  end

  defp put_tool_calls(metadata, nil), do: metadata
  defp put_tool_calls(metadata, []), do: metadata

  defp put_tool_calls(metadata, tool_calls) when is_list(tool_calls) do
    Map.put(metadata, :tool_calls, Enum.map(tool_calls, &tool_call_name/1))
  end

  defp tool_call_name(%{"function" => %{"name" => name}}), do: name
  defp tool_call_name(%{function: %{name: name}}), do: name
  defp tool_call_name(%{"name" => name}), do: name
  defp tool_call_name(%{name: name}), do: name
  defp tool_call_name(other), do: inspect(other)
end
