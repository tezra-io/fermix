defmodule FermixOpik.ArizePhoenix.SpansTest do
  use ExUnit.Case, async: true

  alias FermixOpik.ArizePhoenix.Spans

  @trace_uuid "019B3A1E-4C00-7A11-8B22-3C44D55E6F70"
  @trace_hex "019b3a1e4c007a118b223c44d55e6f70"
  @root_id "8b223c44d55e6f70"

  @wrapper_uuid "019b3a1e-4c01-7b22-9c33-4d55e6f70a81"
  @llm_uuid "019b3a1e-4c05-7c33-ad44-5e66f70a8192"

  defp trace(fields \\ %{}) do
    Map.merge(
      %{
        id: @trace_uuid,
        project_name: "fermix",
        name: "agent:main",
        start_time: "2026-12-19T09:15:02.000Z",
        end_time: "2026-12-19T09:15:09.480Z"
      },
      fields
    )
  end

  defp span(fields) do
    Map.merge(
      %{
        id: @wrapper_uuid,
        trace_id: @trace_uuid,
        project_name: "fermix",
        name: "agent:main",
        type: "general",
        start_time: "2026-12-19T09:15:02.010Z",
        end_time: "2026-12-19T09:15:09.470Z"
      },
      fields
    )
  end

  defp translate(trace, spans \\ []), do: Spans.from_closed(%{trace: trace, spans: spans})

  defp root(trace, spans \\ []), do: trace |> translate(spans) |> hd()

  defp child(span_fields) do
    [_root, child] = translate(trace(), [span(span_fields)])
    child
  end

  describe "the root span" do
    test "is the trace row: its name and times, kind CHAIN, no parent" do
      root = root(trace())

      assert root.name == "agent:main"
      assert root.span_kind == "CHAIN"
      assert root.parent_id == nil
      assert root.start_time == "2026-12-19T09:15:02.000Z"
      assert root.end_time == "2026-12-19T09:15:09.480Z"
    end

    test "takes the trace UUID's 32 hex digits, downcased, and its last 16 as the span id" do
      assert root(trace()).context == %{trace_id: @trace_hex, span_id: @root_id}
    end

    test "comes first, followed by one span per closed span, in order" do
      spans = [span(%{id: @wrapper_uuid}), span(%{id: @llm_uuid, type: "llm"})]

      assert [root, wrapper, llm] = translate(trace(), spans)
      assert root.context.span_id == @root_id
      assert wrapper.context.span_id == "9c334d55e6f70a81"
      assert llm.context.span_id == "ad445e66f70a8192"
    end

    test "carries the trace's tags and thread as tag.tags and session.id" do
      attributes = root(trace(%{tags: ["main"], thread_id: "cli:eval-quartz-07"})).attributes

      assert attributes["tag.tags"] == ["main"]
      assert attributes["session.id"] == "cli:eval-quartz-07"
    end

    test "counts the child spans of this delivery in fermix.span_count" do
      assert root(trace()).attributes["fermix.span_count"] == 0

      spans = [span(%{id: @wrapper_uuid}), span(%{id: @llm_uuid})]
      assert root(trace(), spans).attributes["fermix.span_count"] == 2
    end
  end

  describe "a child span" do
    test "shares the trace id and takes the last 16 hex digits of its own UUID" do
      assert child(%{}).context == %{trace_id: @trace_hex, span_id: "9c334d55e6f70a81"}
    end

    test "hangs off its parent by the parent's last 16 hex digits" do
      assert child(%{parent_span_id: @llm_uuid}).parent_id == "ad445e66f70a8192"
    end

    test "hangs off the root when it has no parent, absent or nil" do
      assert child(%{}).parent_id == @root_id
      assert child(%{parent_span_id: nil}).parent_id == @root_id
    end

    test "maps its type to a span kind" do
      assert child(%{type: "llm"}).span_kind == "LLM"
      assert child(%{type: "tool"}).span_kind == "TOOL"
      assert child(%{type: "general"}).span_kind == "CHAIN"
      assert child(%{type: "guardrail"}).span_kind == "CHAIN"
    end

    test "keeps its name and times unchanged" do
      child = child(%{name: "checklist_read"})

      assert child.name == "checklist_read"
      assert child.start_time == "2026-12-19T09:15:02.010Z"
      assert child.end_time == "2026-12-19T09:15:09.470Z"
    end

    test "never carries the root-only attributes" do
      attributes = child(%{}).attributes

      refute Map.has_key?(attributes, "tag.tags")
      refute Map.has_key?(attributes, "session.id")
      refute Map.has_key?(attributes, "fermix.span_count")
    end
  end

  describe "status" do
    test "a span without error_info is OK with no message and no events" do
      child = child(%{})

      assert child.status_code == "OK"
      assert child.status_message == ""
      assert child.events == []
    end

    test "error_info becomes ERROR, a type: message status and an exception event at the end" do
      child =
        child(%{
          error_info: %{
            exception_type: "navigation_timeout",
            message: "the page did not load within 30 s"
          }
        })

      assert child.status_code == "ERROR"
      assert child.status_message == "navigation_timeout: the page did not load within 30 s"

      assert child.events == [
               %{
                 name: "exception",
                 timestamp: "2026-12-19T09:15:09.470Z",
                 attributes: %{
                   "exception.type" => "navigation_timeout",
                   "exception.message" => "the page did not load within 30 s"
                 }
               }
             ]
    end

    test "a failed trace marks its root the same way, at the trace's end" do
      root =
        root(trace(%{error_info: %{exception_type: "TurnError", message: "provider refused"}}))

      assert root.status_code == "ERROR"
      assert root.status_message == "TurnError: provider refused"
      assert [%{name: "exception", timestamp: "2026-12-19T09:15:09.480Z"}] = root.events
    end
  end

  describe "input, output and metadata" do
    test "text input and output become plain-text values" do
      attributes = child(%{input: %{text: "hello"}, output: %{text: "hi there"}}).attributes

      assert attributes["input.value"] == "hello"
      assert attributes["input.mime_type"] == "text/plain"
      assert attributes["output.value"] == "hi there"
      assert attributes["output.mime_type"] == "text/plain"
    end

    test "a structured value becomes JSON, input and output alike" do
      input = %{messages: [%{role: "user", content: "hello"}]}
      attributes = child(%{input: %{value: input}, output: %{value: ["a", 1]}}).attributes

      assert Jason.decode!(attributes["input.value"]) == %{
               "messages" => [%{"role" => "user", "content" => "hello"}]
             }

      assert attributes["input.mime_type"] == "application/json"
      assert attributes["output.value"] == ~s(["a",1])
      assert attributes["output.mime_type"] == "application/json"
    end

    test "the root carries the trace's input and output by the same rule" do
      attributes = root(trace(%{input: %{text: "q"}, output: %{value: %{ok: true}}})).attributes

      assert attributes["input.value"] == "q"
      assert attributes["output.value"] == ~s({"ok":true})
      assert attributes["output.mime_type"] == "application/json"
    end

    test "metadata is one JSON string, so dotted keys survive" do
      attributes = child(%{metadata: %{"a.b" => 1, "status" => "ok"}}).attributes

      assert is_binary(attributes["metadata"])
      assert Jason.decode!(attributes["metadata"]) == %{"a.b" => 1, "status" => "ok"}
    end

    # The VM orders a small map's atom keys by when each atom was made, so an
    # unsorted encoding would change between runs; the JSON strings must not.
    test "every JSON string orders its keys, at every depth" do
      attributes =
        child(%{
          metadata: %{"Mid" => 3, zeta: 1, alpha: %{yak: 1, bee: 2}},
          input: %{value: [%{role: "user", content: "hi"}]}
        }).attributes

      assert attributes["metadata"] == ~s({"Mid":3,"alpha":{"bee":2,"yak":1},"zeta":1})
      assert attributes["input.value"] == ~s([{"content":"hi","role":"user"}])
    end

    test "empty or absent metadata, input and output add no attribute at all" do
      assert child(%{metadata: %{}}).attributes == %{}
      assert child(%{}).attributes == %{}
      assert root(trace(%{metadata: %{}})).attributes == %{"fermix.span_count" => 0}
    end
  end

  describe "an LLM span" do
    test "carries model, provider and every token count, cache reads and writes included" do
      attributes =
        child(%{
          type: "llm",
          model: "claude-opus-5-5",
          provider: "anthropic",
          usage: %{
            prompt_tokens: 2400,
            completion_tokens: 180,
            total_tokens: 2580,
            cached_input_tokens: 1800,
            cache_creation_input_tokens: 400
          }
        }).attributes

      assert attributes == %{
               "llm.model_name" => "claude-opus-5-5",
               "llm.provider" => "anthropic",
               "llm.token_count.prompt" => 2400,
               "llm.token_count.completion" => 180,
               "llm.token_count.total" => 2580,
               "llm.token_count.prompt_details.cache_read" => 1800,
               "llm.token_count.prompt_details.cache_write" => 400
             }
    end

    test "keeps Fermix's provider string unchanged and leaves out counts it was not given" do
      attributes =
        child(%{
          type: "llm",
          model: "mistral-large-latest",
          provider: "mistral",
          usage: %{prompt_tokens: 10, completion_tokens: 2, total_tokens: 12}
        }).attributes

      assert attributes["llm.provider"] == "mistral"
      refute Map.has_key?(attributes, "llm.token_count.prompt_details.cache_read")
      refute Map.has_key?(attributes, "llm.token_count.prompt_details.cache_write")
    end

    test "an LLM span with no model, provider or usage carries no llm attribute" do
      assert child(%{type: "llm"}).attributes == %{}
    end

    test "model fields on a span that is not an LLM call stay off it" do
      assert child(%{type: "general", model: "gpt-5.2", provider: "openai"}).attributes == %{}
    end
  end

  test "an id that is not a UUID fails loudly" do
    assert_raise ArgumentError, ~r/not a UUID/, fn -> translate(trace(%{id: "t1"})) end
  end

  # The traces above are written by hand. These are what `FermixOpik.Aggregation`
  # closes from the events a turn emits, the input the Sender hands this module,
  # where a raise drops the whole trace for Phoenix alone.
  describe "a trace Aggregation closed" do
    alias FermixOpik.Aggregation

    @session "main-phx-1"
    @turn_meta %{channel: :cli, chat_id: "eval-quartz-07", sender: "eval-runner", agent: "main"}

    defp aggregate(events) do
      base = ~U[2026-12-19 09:15:00.000Z]

      {state, closed} =
        events
        |> Enum.with_index()
        |> Enum.reduce({Aggregation.new(project: "fermix", ttl_ms: 120_000), []}, fn
          {{event, meas, meta}, i}, {state, acc} ->
            at = %{at: DateTime.add(base, i, :second), mono: i * 1_000_000}
            {state, new} = Aggregation.apply_event(state, event, meas, meta, at)
            {state, acc ++ new}
        end)

      {_state, drained} = Aggregation.drain(state)
      closed ++ drained
    end

    defp provider_call(session, status, extra \\ %{}) do
      {[:fermix, :provider, :call], %{duration_ms: 900},
       Map.merge(
         %{provider: :anthropic, model: "claude-opus-5-5", status: status, session_id: session},
         extra
       )}
    end

    defp tool_call(session, tool, extra) do
      {[:fermix, :tool, :exec], %{duration_ms: 300},
       Map.merge(%{tool: tool, session_id: session}, extra)}
    end

    # Translated and encoded as the client sends it: one root, then one child per
    # closed span, every child under the root or another child of the same trace.
    defp assert_sendable(%{trace: trace, spans: spans} = closed) do
      phoenix = Spans.from_closed(closed)
      assert is_binary(Jason.encode!(%{data: phoenix}))
      assert length(phoenix) == length(spans) + 1

      assert [root] = Enum.filter(phoenix, &is_nil(&1.parent_id))
      assert root == hd(phoenix) and root.name == trace.name
      assert root.attributes["fermix.span_count"] == length(spans)

      ids = MapSet.new(phoenix, & &1.context.span_id)
      assert MapSet.size(ids) == length(phoenix)
      assert Enum.all?(phoenix, &(&1.context.trace_id == root.context.trace_id))
      assert Enum.all?(tl(phoenix), &MapSet.member?(ids, &1.parent_id))
      phoenix
    end

    test "an agent turn with LLM calls, tools and a subagent whose tool failed" do
      subagent = %{name: "researcher", role: "worker", session_id: "sub-phx-1"}

      closed =
        aggregate([
          provider_call(@session, :ok, %{
            tokens: %{prompt: 1800, completion: 120, cached: 1200, cache_write: 300},
            reasoning_effort: "high"
          }),
          tool_call(@session, "checklist_read", %{
            success: true,
            input: %{scope: "all"},
            output: "Weekend errands: hardware store"
          }),
          {[:fermix, :agent, :start], %{}, Map.put(subagent, :parent_session, @session)},
          provider_call("sub-phx-1", :ok, %{
            provider: :openai,
            model: "gpt-5.2",
            tokens: %{prompt: 1500, completion: 180}
          }),
          tool_call("sub-phx-1", "browser", %{
            success: false,
            error_code: "navigation_timeout",
            error_summary: "the page did not load within 30 s"
          }),
          {[:fermix, :agent, :task_complete], %{duration_ms: 800, iterations: 2},
           Map.put(subagent, :parent_session, @session)},
          {[:fermix, :agent, :message], %{iterations: 3, total_tokens: 3600},
           Map.merge(@turn_meta, %{
             session_id: @session,
             input: "Which lists mention the hardware store?",
             output: "Two lists mention it."
           })}
        ])

      assert [turn] = closed
      phoenix = assert_sendable(turn)
      kinds = Enum.frequencies_by(phoenix, & &1.span_kind)
      assert %{"LLM" => 2, "TOOL" => 2} = kinds

      browser = Enum.find(phoenix, &(&1.name == "browser"))
      assert browser.status_code == "ERROR"
      assert browser.status_message == "navigation_timeout: the page did not load within 30 s"
    end

    test "a failed turn, its provider call errored and its reason a tuple" do
      closed =
        aggregate([
          provider_call(@session, :error),
          {[:fermix, :agent, :message_error], %{count: 1},
           Map.merge(@turn_meta, %{
             session_id: @session,
             input: "why did that reply post five times?",
             reason: {:provider_transport_error, %{kind: :transport_closed}}
           })}
        ])

      assert [turn] = closed
      [root | _children] = assert_sendable(turn)
      assert root.status_code == "ERROR"
      assert root.status_message =~ "TurnError: "
      assert root.status_message =~ "transport_closed"
    end

    test "a turn that never closed, shipped by the drain" do
      closed =
        aggregate([
          provider_call(@session, :ok, %{tokens: %{prompt: 40, completion: 8}}),
          tool_call(@session, "shell", %{success: true, input: %{command: "ls"}})
        ])

      assert [turn] = closed
      assert_sendable(turn)
    end
  end
end
