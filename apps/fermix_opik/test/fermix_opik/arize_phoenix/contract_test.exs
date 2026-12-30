defmodule FermixOpik.ArizePhoenix.ContractTest do
  @moduledoc """
  Holds the Phoenix translation to the cross-language golden file. The eval
  harness's Phoenix reader tests read the same file, so the exporter and the
  reader cannot drift apart without one side failing.
  """
  use ExUnit.Case, async: true

  alias FermixOpik.ArizePhoenix.Spans

  @golden Path.expand("../../fixtures/arize_phoenix_contract.json", __DIR__)

  @question "Which of my lists mention the hardware store, and is it open on Saturday?"
  @answer "Two lists mention it: Weekend errands and Porch repair. I could not load its hours page, so I can't confirm Saturday."

  @trace_id "01a28d95-4df0-73a1-9c2d-3e4f5a6b7c8d"
  @main_id "01a28d95-4df0-74b2-ad3e-4f5a6b7c8d9e"
  @llm1_id "01a28d95-4e68-75c3-be4f-5a6b7c8d9eaf"
  @tool1_id "01a28d95-55f2-76d4-8f5a-6b7c8d9eafb0"
  @sub_id "01a28d95-5688-77e5-9a6b-7c8d9eafb0c1"
  @llm2_id "01a28d95-56ba-78f6-ab7c-8d9eafb0c1d2"
  @tool2_id "01a28d95-5b6a-7907-bc8d-9eafb0c1d2e3"

  # One agent:main turn exactly as `FermixOpik.Aggregation` closes it (atom
  # keys, nils already dropped): its wrapper span, an LLM call with cache
  # counts, a tool call, a subagent whose LLM call and failed tool call nest
  # under it.
  defp closed do
    %{
      trace: %{
        id: @trace_id,
        project_name: "fermix",
        name: "agent:main",
        thread_id: "cli:eval-quartz-07",
        start_time: "2026-12-19T09:15:02.000Z",
        end_time: "2026-12-19T09:15:09.480Z",
        input: %{text: @question},
        output: %{text: @answer},
        metadata: %{
          channel: "cli",
          chat_id: "eval-quartz-07",
          sender: "eval-runner",
          iterations: 3,
          total_tokens: 3600,
          run_id: "run_20261219T091500_k3v9",
          eval_run_id: "eval_20261219T091455_7qx2",
          case_id: "lists-hardware-store",
          turn_index: 0
        },
        tags: ["main"]
      },
      spans: [
        %{
          id: @main_id,
          trace_id: @trace_id,
          project_name: "fermix",
          name: "agent:main",
          type: "general",
          start_time: "2026-12-19T09:15:02.000Z",
          end_time: "2026-12-19T09:15:09.480Z",
          input: %{text: @question},
          metadata: %{iterations: 3, success: true}
        },
        %{
          id: @llm1_id,
          trace_id: @trace_id,
          parent_span_id: @main_id,
          project_name: "fermix",
          name: "llm:claude-opus-5-5",
          type: "llm",
          start_time: "2026-12-19T09:15:02.120Z",
          end_time: "2026-12-19T09:15:04.020Z",
          model: "claude-opus-5-5",
          provider: "anthropic",
          usage: %{
            prompt_tokens: 2400,
            completion_tokens: 180,
            total_tokens: 2580,
            cached_input_tokens: 1800,
            cache_creation_input_tokens: 400
          },
          metadata: %{status: "ok", reasoning_effort: "medium"},
          input: %{value: %{messages: [%{role: "user", content: @question}]}},
          output: %{text: "I'll read your lists, and ask a helper to check the store's hours."}
        },
        %{
          id: @tool1_id,
          trace_id: @trace_id,
          parent_span_id: @main_id,
          project_name: "fermix",
          name: "checklist_read",
          type: "tool",
          start_time: "2026-12-19T09:15:04.050Z",
          end_time: "2026-12-19T09:15:04.090Z",
          metadata: %{result_count: 2},
          input: %{value: %{scope: "all"}},
          output: %{
            text:
              "Weekend errands: hardware store (hinges), bakery. Porch repair: hardware store (stain), sandpaper."
          }
        },
        %{
          id: @sub_id,
          trace_id: @trace_id,
          parent_span_id: @main_id,
          project_name: "fermix",
          name: "subagent:researcher",
          type: "general",
          start_time: "2026-12-19T09:15:04.200Z",
          end_time: "2026-12-19T09:15:08.100Z",
          input: %{text: "Find the hardware store's Saturday opening hours."},
          metadata: %{iterations: 2, success: true}
        },
        %{
          id: @llm2_id,
          trace_id: @trace_id,
          parent_span_id: @sub_id,
          project_name: "fermix",
          name: "llm:gpt-5.2",
          type: "llm",
          start_time: "2026-12-19T09:15:04.250Z",
          end_time: "2026-12-19T09:15:05.400Z",
          model: "gpt-5.2",
          provider: "openai",
          usage: %{prompt_tokens: 900, completion_tokens: 120, total_tokens: 1020},
          metadata: %{status: "ok"}
        },
        %{
          id: @tool2_id,
          trace_id: @trace_id,
          parent_span_id: @sub_id,
          project_name: "fermix",
          name: "browser",
          type: "tool",
          start_time: "2026-12-19T09:15:05.450Z",
          end_time: "2026-12-19T09:15:08.000Z",
          metadata: %{action: "navigate", backend: "cdp"},
          input: %{value: %{action: "navigate", url: "https://hardware.example/hours"}},
          error_info: %{
            exception_type: "navigation_timeout",
            message: "the page did not load within 30 s"
          }
        }
      ]
    }
  end

  defp golden, do: @golden |> File.read!() |> Jason.decode!()

  defp as_json(term), do: term |> Jason.encode!() |> Jason.decode!()

  test "the golden's closed trace is the one built here" do
    assert as_json(closed()) == golden()["closed"]
  end

  test "the translation of that trace is the golden's spans" do
    assert as_json(Spans.from_closed(closed())) == golden()["spans"]
  end
end
