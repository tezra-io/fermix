defmodule FermixOpik.ArizePhoenix.Spans do
  @moduledoc """
  Translates one closed trace into the spans Arize Phoenix's REST API takes —
  the pure half of the Phoenix destination, with no I/O.

  Phoenix stores spans; a trace is the set of spans sharing a trace id. The
  trace row becomes a root span (kind `CHAIN`, no parent) and each closed span a
  child of it, with OpenInference attribute names so Phoenix prices LLM calls
  and groups a conversation's turns into a session. Every rule here was checked
  against a live Phoenix; `test/fixtures/arize_phoenix_contract.json` holds them
  for a realistic turn, and the eval harness's Phoenix reader reads that file
  too.

  Ids: the trace UUID's 32 hex digits are the trace id, and the last 16 hex
  digits of a UUID (its random part) are a span id — the trace's for the root,
  each span's own for a child. `fermix.span_count` on the root says how many
  children this delivery holds, because Phoenix inserts accepted spans from a
  queue and a reader needs to tell a complete trace from one still arriving.
  """

  @kinds %{"llm" => "LLM", "tool" => "TOOL"}

  @token_counts [
    prompt_tokens: "llm.token_count.prompt",
    completion_tokens: "llm.token_count.completion",
    total_tokens: "llm.token_count.total",
    cached_input_tokens: "llm.token_count.prompt_details.cache_read",
    cache_creation_input_tokens: "llm.token_count.prompt_details.cache_write"
  ]

  @doc "The Phoenix spans for one closed trace: the root span, then one per closed span."
  @spec from_closed(FermixOpik.Aggregation.closed()) :: [map()]
  def from_closed(%{trace: trace, spans: spans}) when is_list(spans) do
    trace_id = hex(trace.id)
    root_id = span_id(trace.id)

    [
      root_span(trace, trace_id, root_id, length(spans))
      | Enum.map(spans, &child_span(&1, trace_id, root_id))
    ]
  end

  defp root_span(trace, trace_id, root_id, span_count) do
    attributes =
      %{"fermix.span_count" => span_count}
      |> put_common(trace)
      |> put_present("tag.tags", trace[:tags])
      |> put_present("session.id", trace[:thread_id])

    %{
      name: trace.name,
      context: %{trace_id: trace_id, span_id: root_id},
      span_kind: "CHAIN",
      parent_id: nil,
      start_time: trace.start_time,
      end_time: trace.end_time,
      attributes: attributes
    }
    |> Map.merge(status(trace[:error_info], trace.end_time))
  end

  defp child_span(span, trace_id, root_id) do
    %{
      name: span.name,
      context: %{trace_id: trace_id, span_id: span_id(span.id)},
      span_kind: Map.get(@kinds, span[:type], "CHAIN"),
      parent_id: parent_id(span[:parent_span_id], root_id),
      start_time: span.start_time,
      end_time: span.end_time,
      attributes: %{} |> put_common(span) |> put_llm(span)
    }
    |> Map.merge(status(span[:error_info], span.end_time))
  end

  defp parent_id(nil, root_id), do: root_id
  defp parent_id(parent_uuid, _root_id), do: span_id(parent_uuid)

  defp put_common(attributes, row) do
    attributes
    |> put_io("input", row[:input])
    |> put_io("output", row[:output])
    |> put_metadata(row[:metadata])
  end

  defp put_io(attributes, _prefix, nil), do: attributes

  defp put_io(attributes, prefix, %{text: text}) do
    attributes
    |> Map.put(prefix <> ".value", text)
    |> Map.put(prefix <> ".mime_type", "text/plain")
  end

  defp put_io(attributes, prefix, %{value: value}) do
    attributes
    |> Map.put(prefix <> ".value", json(value))
    |> Map.put(prefix <> ".mime_type", "application/json")
  end

  # One JSON string, so keys holding dots survive Phoenix's attribute handling.
  defp put_metadata(attributes, metadata) when metadata in [nil, %{}], do: attributes
  defp put_metadata(attributes, metadata), do: Map.put(attributes, "metadata", json(metadata))

  defp put_llm(attributes, %{type: "llm"} = span) do
    usage = span[:usage] || %{}

    attributes =
      attributes
      |> put_present("llm.model_name", span[:model])
      |> put_present("llm.provider", span[:provider])

    Enum.reduce(@token_counts, attributes, fn {key, name}, acc ->
      put_present(acc, name, usage[key])
    end)
  end

  defp put_llm(attributes, _span), do: attributes

  defp status(nil, _ended), do: %{status_code: "OK", status_message: "", events: []}

  defp status(%{exception_type: type, message: message}, ended) do
    type = text(type)
    message = text(message)

    %{
      status_code: "ERROR",
      status_message: "#{type}: #{message}",
      events: [
        %{
          name: "exception",
          timestamp: ended,
          attributes: %{"exception.type" => type, "exception.message" => message}
        }
      ]
    }
  end

  defp put_present(attributes, _name, nil), do: attributes
  defp put_present(attributes, name, value), do: Map.put(attributes, name, value)

  defp span_id(uuid), do: uuid |> hex() |> binary_part(16, 16)

  defp hex(uuid) when is_binary(uuid) do
    hex = uuid |> String.replace("-", "") |> String.downcase()

    if String.match?(hex, ~r/\A[0-9a-f]{32}\z/),
      do: hex,
      else: raise(ArgumentError, "trace export id #{inspect(uuid)} is not a UUID")
  end

  # The VM orders a small map's atom keys by when each atom was created, so
  # keys are sorted here: the same trace always encodes to the same string.
  defp json(value), do: value |> sorted() |> Jason.encode!()

  defp sorted(map) when is_map(map) and not is_struct(map) do
    map
    |> Enum.map(fn {key, value} -> {to_string(key), sorted(value)} end)
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Jason.OrderedObject.new()
  end

  defp sorted(list) when is_list(list), do: Enum.map(list, &sorted/1)
  defp sorted(other), do: other

  defp text(value) when is_binary(value), do: value
  defp text(value) when is_atom(value), do: Atom.to_string(value)
  defp text(value), do: inspect(value)
end
