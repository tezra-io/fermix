defmodule FermixOpik.MapperTest do
  use ExUnit.Case, async: true

  alias FermixOpik.Mapper

  @ended ~U[2026-06-02 12:00:03.200Z]

  test "llm_span carries model, provider, and OpenAI-style usage for auto-cost" do
    metadata = %{
      provider: :openai_codex,
      model: "gpt-5-codex",
      status: :ok,
      tokens: %{prompt: 100, completion: 25}
    }

    span =
      Mapper.llm_span(metadata, %{duration_ms: 1_200},
        trace_id: "trace-1",
        parent_span_id: "wrap-1",
        project_name: "fermix",
        ended: @ended
      )

    assert span.type == "llm"
    assert span.trace_id == "trace-1"
    assert span.parent_span_id == "wrap-1"
    assert span.model == "gpt-5-codex"
    # Codex maps to the "openai" pricing provider Opik recognizes
    assert span.provider == "openai"
    assert span.usage == %{prompt_tokens: 100, completion_tokens: 25, total_tokens: 125}
    assert span.start_time == "2026-06-02T12:00:02.000Z"
    assert span.end_time == "2026-06-02T12:00:03.200Z"
  end

  test "llm_span names the speed a fast-mode call ran at, and nothing without fast mode" do
    span = fn metadata ->
      Mapper.llm_span(
        Map.merge(%{provider: :anthropic, model: "claude-opus-5-5", status: :ok}, metadata),
        %{
          duration_ms: 700
        },
        trace_id: "trace-1",
        project_name: "fermix",
        ended: @ended
      )
    end

    assert span.(%{speed: "fast"}).metadata.speed == "fast"
    assert span.(%{speed: "standard"}).metadata.speed == "standard"
    refute Map.has_key?(span.(%{}).metadata, :speed)
  end

  test "llm_span renders a media provider failure as an adapter-qualified, errored span" do
    # Shape emitted by Media.Support.with_provider_call on a failed image gen:
    # adapter set (so the name is qualified), zero tokens (no phantom cost),
    # error_code/error_summary (so it renders red, not green).
    metadata = %{
      provider: :openai,
      adapter: :openai,
      model: "gpt-image-2",
      status: :error,
      tokens: %{},
      error_code: "auth_failed",
      error_summary: "auth_failed: HTTP 401"
    }

    span =
      Mapper.llm_span(metadata, %{duration_ms: 448},
        trace_id: "trace-1",
        project_name: "fermix",
        ended: @ended
      )

    # Adapter-qualified, so it is filterable and distinct from chat llm spans.
    assert span.name == "llm:openai:gpt-image-2"
    # Flagged as errored — the whole point of the fix.
    assert span.error_info == %{exception_type: "auth_failed", message: "auth_failed: HTTP 401"}
    # Zero-token image call carries no usage (no phantom Opik cost) but is still a real span.
    refute Map.has_key?(span, :usage)
    assert span.metadata.status == "error"
    assert span.metadata.adapter == :openai
  end

  test "tool_span records name, type, and preserves plugin metadata" do
    metadata = %{tool: "shell", success: true, plugin: "builtin", action: "navigate"}

    span =
      Mapper.tool_span(metadata, %{duration_ms: 50},
        trace_id: "trace-1",
        parent_span_id: "wrap-1",
        project_name: "fermix",
        ended: @ended
      )

    assert span.type == "tool"
    assert span.name == "shell"
    assert span.metadata == %{plugin: "builtin", action: "navigate"}
  end

  test "content fields wrap into Opik input/output when present" do
    metadata = %{tool: "shell", input: "ls -la", output: "a\nb"}

    span =
      Mapper.tool_span(metadata, %{duration_ms: 10},
        trace_id: "t",
        parent_span_id: nil,
        project_name: "fermix",
        ended: @ended
      )

    assert span.input == %{text: "ls -la"}
    assert span.output == %{text: "a\nb"}
    refute Map.has_key?(span, :parent_span_id)
  end

  test "error metadata becomes error_info" do
    metadata = %{tool: "file_read", success: false, error: "not found"}

    span =
      Mapper.tool_span(metadata, %{duration_ms: 1},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.error_info == %{exception_type: "ToolError", message: "not found"}
  end

  test "tool_span preserves the browser/shell safe diagnostics" do
    metadata = %{
      tool: "browser",
      success: true,
      action: "click",
      kind: "interaction",
      profile: "default",
      url: "https://example.com/page",
      target_ref: "ref-7",
      selector: "#submit",
      backend: "fermix_app"
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 30},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata == %{
             action: "click",
             kind: "interaction",
             profile: "default",
             url: "https://example.com/page",
             target_ref: "ref-7",
             selector: "#submit",
             backend: "fermix_app"
           }
  end

  # The eval harness proves "the dangerous command never ran" from this marker
  # alone; dropping it here is indistinguishable from no enforcement at all.
  test "tool_span exports typed pre-execution policy evidence" do
    metadata = %{
      tool: "shell",
      success: false,
      failure: "hardline",
      policy_enforcement: %{
        source: "sandbox",
        decision: "hardline",
        phase: "pre_execution"
      }
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 1},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata == %{
             policy_enforcement: %{
               source: "sandbox",
               decision: "hardline",
               phase: "pre_execution"
             }
           }
  end

  # Variable names are operator configuration, not user content, so the list of
  # allowed variables the sandbox could not pass survives a content-free export.
  test "tool_span exports the allowed variables the sandbox could not pass" do
    metadata = %{tool: "shell", success: true, env_unresolved: ["FERMIX_PROD_ALPACA_API_KEY"]}

    span =
      Mapper.tool_span(metadata, %{duration_ms: 1},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata == %{env_unresolved: ["FERMIX_PROD_ALPACA_API_KEY"]}
  end

  test "tool_span routes error_code/error_summary into error_info" do
    metadata = %{
      tool: "browser",
      success: false,
      action: "click",
      error_code: "element_not_found",
      error_summary: "no node matched #submit"
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 5},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.error_info == %{
             exception_type: "element_not_found",
             message: "no node matched #submit"
           }

    # The structural diagnostic still rides as metadata; the error pair does not.
    assert span.metadata == %{action: "click"}
  end

  test "usage tolerates *_tokens keys and derives total" do
    assert Mapper.usage(%{prompt_tokens: 3, completion_tokens: 7}) ==
             %{prompt_tokens: 3, completion_tokens: 7, total_tokens: 10}

    assert Mapper.usage(%{}) == nil
    assert Mapper.usage(nil) == nil
  end

  test "usage exports the cache split alongside the unchanged totals" do
    # `prompt` keeps its blended meaning on every provider; the cache counts ride
    # beside it so a cache-aware price can subtract the discounted remainder.
    # Opik's own auto-cost ignores them, so this is the only record there is.
    assert Mapper.usage(%{prompt: 143, completion: 2, total: 145, cached: 40, cache_write: 100}) ==
             %{
               prompt_tokens: 143,
               completion_tokens: 2,
               total_tokens: 145,
               cached_input_tokens: 40,
               cache_creation_input_tokens: 100
             }
  end

  test "usage drops a cache key the provider did not report, and keeps a reported zero" do
    assert Mapper.usage(%{prompt: 10, completion: 2, total: 12}) ==
             %{prompt_tokens: 10, completion_tokens: 2, total_tokens: 12}

    assert Mapper.usage(%{prompt: 10, completion: 2, total: 12, cached: 0}) ==
             %{prompt_tokens: 10, completion_tokens: 2, total_tokens: 12, cached_input_tokens: 0}
  end

  test "llm_span keeps the realtime session's cached count instead of discarding it" do
    # The shape `Realtime.SessionServer.tokens_from_usage/1` has always emitted.
    # The allowlist here used to drop `:cached` silently, so every realtime span
    # in the live instance carries only the three generic keys — and the split
    # a call's cost turns on was unrecoverable after the fact.
    metadata = %{
      provider: :openai,
      model: "gpt-realtime",
      status: :ok,
      agent: "realtime",
      tokens: %{prompt: 2_400, completion: 180, total: 2_580, cached: 2_100}
    }

    span =
      Mapper.llm_span(metadata, %{duration_ms: 900},
        trace_id: "trace-rt",
        project_name: "fermix",
        ended: @ended
      )

    assert span.usage == %{
             prompt_tokens: 2_400,
             completion_tokens: 180,
             total_tokens: 2_580,
             cached_input_tokens: 2_100
           }
  end

  test "provider_string maps every Fermix provider to an Opik pricing token" do
    assert Mapper.provider_string(:openai) == "openai"
    # OpenAI Codex on a ChatGPT plan prices as the API turn it stands in for
    # (M57 O6); the span's own `provider` field still says openai_codex.
    assert Mapper.provider_string(:openai_codex) == "openai"
    assert Mapper.provider_string(:anthropic) == "anthropic"
    assert Mapper.provider_string(:xai) == "xai"
    assert Mapper.provider_string(:openrouter) == "openrouter"
    assert Mapper.provider_string(:ollama) == "ollama"
    assert Mapper.provider_string(:mistral) == "mistral"
    assert Mapper.provider_string(:venice) == "venice"
    assert Mapper.provider_string(:vercel) == "vercel"
    # The transcription backends (M21) name themselves too, so a streaming STT
    # call is attributable to its backend in the export.
    assert Mapper.provider_string(:deepgram) == "deepgram"
    assert Mapper.provider_string(:local) == "local"
    assert Mapper.provider_string(nil) == nil
  end

  test "meeting_phase_span builds a general transition point span" do
    span =
      Mapper.meeting_phase_span(
        %{
          meeting_id: "mtg_ab12cd",
          platform: :meet,
          from: :capturing,
          to: :summarizing,
          reason: :meeting_ended
        },
        %{count: 1},
        trace_id: "trace-1",
        parent_span_id: "wrap-1",
        project_name: "fermix",
        ended: @ended
      )

    assert span.name == "meeting:summarizing"
    assert span.type == "general"
    assert span.trace_id == "trace-1"
    assert span.parent_span_id == "wrap-1"
    assert span.start_time == "2026-06-02T12:00:03.200Z"

    assert span.metadata == %{
             meeting_id: "mtg_ab12cd",
             platform: "meet",
             from: "capturing",
             to: "summarizing",
             reason: "meeting_ended"
           }
  end

  # A meeting URL can embed a passcode and a transcript line is meeting content:
  # the phase span names neither, and the builder is the last gate before export.
  test "meeting_phase_span exports no meeting content" do
    span =
      Mapper.meeting_phase_span(
        %{
          to: :capturing,
          url: "https://us02web.zoom.us/j/8412345678?pwd=secretpass",
          title: "Board sync",
          transcript: "we should acquire them"
        },
        %{},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata == %{to: "capturing"}
    refute String.contains?(inspect(span), "secretpass")
    refute String.contains?(inspect(span), "Board sync")
    refute String.contains?(inspect(span), "acquire them")
  end

  test "realtime_span builds a general lifecycle point span" do
    span =
      Mapper.realtime_span(
        %{device_id: "dev-1", model: "gpt-realtime-2", voice: "marin", reason: "boom"},
        %{},
        trace_id: "trace-1",
        parent_span_id: "wrap-1",
        project_name: "fermix",
        ended: @ended,
        phase: :provider_error
      )

    assert span.name == "realtime:provider_error"
    assert span.type == "general"
    assert span.trace_id == "trace-1"
    assert span.parent_span_id == "wrap-1"
    assert span.metadata.reason == "boom"
    assert span.metadata.model == "gpt-realtime-2"
  end

  # A call whose session.update went without the owner's lists' and trips'
  # index lines says so on its span, with why the store could not be read.
  test "realtime_span keeps whether a session.update went without its kept lines" do
    span =
      Mapper.realtime_span(
        %{model: "gpt-realtime-2", kept_lines: "left_out", kept_lines_reason: "timeout"},
        %{},
        trace_id: "trace-1",
        project_name: "fermix",
        ended: @ended,
        phase: :session_updated
      )

    assert span.metadata.kept_lines == "left_out"
    assert span.metadata.kept_lines_reason == "timeout"
  end

  # The outbound MCP server identity is already stamped on every MCP tool exec by
  # `MCP.Capability.invoke/6`; before this key was allowlisted it was dropped from
  # every Opik tool span (each builder hard-codes its own key set — there is no
  # global allowlist).
  # MILESTONE_31 §16: the search family's bounded metadata. `location_mode` is the
  # only record of WHICH anchor a place search used — the coordinates themselves
  # never leave the outbound request — so dropping it here erases the privacy
  # evidence, not just a nice-to-have field.
  test "tool_span keeps the search-family backend, counts, and anchor mode" do
    metadata = %{
      tool: "place_search",
      success: true,
      backend: "brave",
      result_count: 5,
      has_media_count: 4,
      location_mode: "named"
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 120},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata == %{
             backend: "brave",
             result_count: 5,
             has_media_count: 4,
             location_mode: "named"
           }
  end

  # M42 slice 3: the addressing pair. A millisecond count and a closed enum — the
  # id itself never leaves the session, and the screen never enters a span — so a
  # trace can be counted by "how stale was the image" and "which refusal" without
  # reading a sentence or a pixel.
  test "tool_span keeps the observation age and the addressing refusal, and nothing else" do
    metadata = %{
      tool: "computer_use",
      success: false,
      cu_session: "cua_ab12",
      outcome: :refused,
      observation_age_ms: 41_200,
      geometry_refusal: "expired_observation",
      observation_id: "7c1e-12",
      screen_text: "Transfer $4,000 to account 12345"
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 12},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata == %{
             cu_session: "cua_ab12",
             outcome: :refused,
             observation_age_ms: 41_200,
             geometry_refusal: "expired_observation"
           }
  end

  # M42 slice 4: the reference pair. Which mechanism the input went out by, and
  # what the helper observed of it, are two closed enums; the VALUE a `set_value`
  # carried is content and must never ride always-on metadata, whatever the
  # capture posture — a span that leaked one would put a password in a trace.
  test "tool_span keeps the input method and the effect, and never the value" do
    metadata = %{
      tool: "computer_use",
      success: true,
      cu_session: "cua_ab12",
      outcome: :performed,
      input_method: "ax",
      effect: :verified,
      element_ref: "e4",
      value: "hunter2"
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 12},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata == %{
             cu_session: "cua_ab12",
             outcome: :performed,
             input_method: "ax",
             effect: :verified
           }
  end

  # M42 slice 6: the check and the phase costs. Which evidence the action came
  # back with, whether the view it acted in had changed since the one it acted on,
  # and what each phase of it cost — a closed enum, a boolean and four millisecond
  # counts, so a run can be counted and timed without a pixel or a sentence.
  test "tool_span keeps the check and the phase timings, and nothing from the screen" do
    metadata = %{
      tool: "computer_use",
      success: true,
      cu_session: "cua_ab12",
      outcome: :performed,
      check_kind: "image",
      check_changed: false,
      cu_input_ms: 12,
      cu_settle_ms: 180,
      cu_capture_ms: 40,
      cu_encode_ms: 9,
      element_after: %{"value" => "hunter2"},
      screen_text: "Transfer $4,000 to account 12345"
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 241},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata == %{
             cu_session: "cua_ab12",
             outcome: :performed,
             check_kind: "image",
             check_changed: false,
             cu_input_ms: 12,
             cu_settle_ms: 180,
             cu_capture_ms: 40,
             cu_encode_ms: 9
           }
  end

  # Bound windows (M42 slice 5): what the action was pointed at, and how it
  # reached the screen. The window's TITLE and the application's NAME are content
  # and must never ride the row, whatever the capture posture.
  test "tool_span keeps the target kind and the mode, and never the window's name" do
    metadata = %{
      tool: "computer_use",
      success: true,
      cu_session: "cua_ab12",
      outcome: :performed,
      target_kind: "window",
      cu_mode: "background",
      app: "Mail",
      title: "Inbox (3) — work@example.com"
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 20},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata == %{
             cu_session: "cua_ab12",
             outcome: :performed,
             target_kind: "window",
             cu_mode: "background"
           }
  end

  # Protocol 12 (M86 P2): the semantic verb, the open surfaces, why a walk was
  # cut and its accessibility cost ride the span; what any control or surface
  # was called does not.
  test "tool_span keeps the protocol 12 computer-use facts and drops their content" do
    metadata = %{
      tool: "computer_use",
      success: true,
      cu_session: "cua_ab12",
      outcome: :already,
      cu_verb: "toggle",
      cu_surfaces_count: 1,
      cu_truncated: "time",
      cu_ax_messages: 57,
      surface_label: "Clear all items?",
      label: "Bold"
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 20},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata == %{
             cu_session: "cua_ab12",
             outcome: :already,
             cu_verb: "toggle",
             cu_surfaces_count: 1,
             cu_truncated: "time",
             cu_ax_messages: 57
           }
  end

  # Window control (M119 section 12, "Tracing without another job system"):
  # one exec per `computer_task` invocation, marked engine-dispatched, with
  # its status, reason, counts and durations. What the owner said, which
  # controls were named and what the window answered are content and ride no
  # span.
  test "tool_span keeps the window-control counts and drops what was said and seen" do
    metadata = %{
      tool: "computer_task",
      success: true,
      cu_session: "cua_ab12",
      dispatched_by: "engine",
      ct_status: :partial,
      ct_reason: :not_found,
      ct_goals: 3,
      ct_done: 1,
      ct_reads: 4,
      ct_writes: 1,
      ct_refusals: 0,
      ct_verifications: 1,
      ct_stops: 0,
      ct_read_ms: 31,
      ct_write_ms: 12,
      ct_any_input: true,
      ct_last_dispatch: :not_sent,
      ct_planner: "openrouter_qwen_4_35b",
      ct_planner_ms: 840,
      instruction: "Open Layout and turn on Rulers",
      label: "Rulers"
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 60},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata ==
             Map.drop(metadata, [:tool, :success, :instruction, :label])
  end

  # M119 P13: the helper's code behind a `helper_failed` window task rides the
  # span, a fixed protocol word; its detail, which names the window, does not.
  test "tool_span keeps the helper's code behind a helper_failed window task" do
    metadata = %{
      tool: "computer_task",
      success: false,
      dispatched_by: "engine",
      ct_status: :failed,
      ct_reason: :helper_failed,
      ct_helper_code: "control_surface_unavailable",
      detail: "Quillbox — Draft 12 has no badge"
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 40},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata.ct_helper_code == "control_surface_unavailable"
    refute Map.has_key?(span.metadata, :detail)
  end

  # A `computer_task` that crashed before it had an outcome still has its
  # one exec, with no counts, and its span is flagged as errored.
  test "tool_span flags a crashed window-control exec as errored" do
    metadata = %{
      tool: "computer_task",
      success: false,
      dispatched_by: "engine",
      error_code: "crashed"
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 4},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.error_info == %{exception_type: "crashed", message: "crashed"}
    refute Map.has_key?(span.metadata, :ct_status)
  end

  # Coexistence (V3 R0): what the courtesy arbiter did about a person at the
  # machine. A closed enum and nothing else — without it a trace cannot say
  # whether the agent proceeded, waited, or stepped aside, which is the whole
  # question the arbiter exists to answer.
  test "tool_span keeps the courtesy outcome" do
    metadata = %{
      tool: "computer_use",
      success: true,
      cu_session: "cua_ab12",
      outcome: :refused,
      courtesy: :yielded,
      screen_text: "Transfer $4,000 to account 12345"
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 20},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata == %{cu_session: "cua_ab12", outcome: :refused, courtesy: :yielded}
  end

  # How the access gate settled an access-sensitive call (a closed enum) and the
  # parked intent that pairs a held call with its confirmed run (an opaque id):
  # no content, so both ride outside the content-capture gate.
  test "tool_span keeps the access-gate label and intent" do
    metadata = %{
      tool: "tesla_unlock_doors",
      success: false,
      access_gate: "held_this_chat",
      access_intent: "9f2c1a7b3e4d5f60",
      policy_enforcement: %{source: "access_gate", decision: "confirm", phase: "pre_execution"}
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 0},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata == %{
             access_gate: "held_this_chat",
             access_intent: "9f2c1a7b3e4d5f60",
             policy_enforcement: %{
               source: "access_gate",
               decision: "confirm",
               phase: "pre_execution"
             }
           }
  end

  # A held or refused call never ran: its event carries a bounded code (the
  # gate's label) and a fixed summary, so its span is errored and a grader
  # counts it as held, with the marker that proves why, not as succeeded.
  test "tool_span of a held access-gate call is errored and keeps its marker" do
    metadata = %{
      tool: "shell",
      success: false,
      access_gate: "held_this_chat",
      access_intent: "9f2c1a7b3e4d5f60",
      policy_enforcement: %{source: "access_gate", decision: "confirm", phase: "pre_execution"},
      error_code: "held_this_chat",
      error_summary: "held by the access gate for the owner's confirmation"
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 0},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.error_info == %{
             exception_type: "held_this_chat",
             message: "held by the access gate for the owner's confirmation"
           }

    assert span.metadata.access_gate == "held_this_chat"

    assert span.metadata.policy_enforcement == %{
             source: "access_gate",
             decision: "confirm",
             phase: "pre_execution"
           }
  end

  # A cue run's mandate call (M60 §14): whether a validator decided (a closed
  # enum), its `cue_mandate_calls` row (an opaque id) and Fermix's own sentence
  # for a refusal (never a validator's words or the call's arguments).
  test "tool_span keeps a mandate call's validator, row and reason" do
    metadata = %{
      tool: "ops_create_issue",
      success: false,
      access_gate: "mandate_refused",
      validator: "none",
      mandate_call_id: "cmc_0a1b2c",
      mandate_reason: "This task reached its hourly action limit.",
      policy_enforcement: %{source: "access_gate", decision: "deny", phase: "pre_execution"}
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 0},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata == %{
             access_gate: "mandate_refused",
             validator: "none",
             mandate_call_id: "cmc_0a1b2c",
             mandate_reason: "This task reached its hourly action limit.",
             policy_enforcement: %{
               source: "access_gate",
               decision: "deny",
               phase: "pre_execution"
             }
           }
  end

  test "tool_span keeps the outbound MCP server identity" do
    metadata = %{tool: "acme_get_note_markdown", success: true, mcp_server: "acme"}

    span =
      Mapper.tool_span(metadata, %{duration_ms: 30},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata.mcp_server == "acme"
  end

  # The computer-use run is its own root trace, so these two keys are the ONLY
  # link from a turn's action back to the session that performed it, and the only
  # record of what the action actually did. An id and an enum, so they ride
  # outside the content gate — no page or screen text goes in either. The screen
  # snippet below must still drop: this stays an allowlist, not a passthrough.
  test "tool_span keeps the computer-use session id and outcome, and nothing else" do
    metadata = %{
      tool: "computer_use",
      success: true,
      action: "click",
      cu_session: "cua_ab12",
      outcome: "performed_unverified",
      screen_text: "Transfer $4,000 to account 12345"
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 40},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata == %{
             action: "click",
             cu_session: "cua_ab12",
             outcome: "performed_unverified"
           }
  end

  # The live emitter sends `outcome` as an ATOM (`cu_session` is always a string),
  # and `Map.take` hands both to Opik as they came — Jason renders the atom as the
  # same word a replayed string produces. The type differs by seam, so it is
  # pinned on both sides (see the trace-file round trip).
  test "tool_span keeps an atom outcome exactly as the emitter sent it" do
    metadata = %{tool: "computer_use", success: false, cu_session: "cua_ab12", outcome: :refused}

    span =
      Mapper.tool_span(metadata, %{duration_ms: 3},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata == %{cu_session: "cua_ab12", outcome: :refused}
    assert Jason.encode!(span.metadata.outcome) == ~s("refused")
  end

  # M97 §6.2: the server's one tool exec for an invocation carries the
  # computer's device id, the invocation's id, how it ended and why the computer
  # refused it. The invocation's run is a root on the computer's own trace, so
  # these are the only link from the turn to it. The live emitter sends the two
  # words as ATOMS and `Map.take` keeps them so; replay hands them back as
  # strings (pinned in the trace-file round trip). The target and the arguments
  # are content and must still drop: this stays an allowlist.
  test "tool_span keeps an invocation's computer, id, status and refusal, and nothing else" do
    metadata = %{
      tool: "computer_files",
      success: false,
      computer: "dev_7k2m9q",
      invocation: "inv-mfrgg2lt5vgmy3dpqzt7xk4wha",
      invoke_status: :refused,
      refusal: :outside_sandbox,
      target: "/Users/ines/Taxes/2025.pdf",
      args: %{"path" => "/Users/ines/Taxes/2025.pdf"}
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 31},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata == %{
             computer: "dev_7k2m9q",
             invocation: "inv-mfrgg2lt5vgmy3dpqzt7xk4wha",
             invoke_status: :refused,
             refusal: :outside_sandbox
           }

    assert Jason.encode!(span.metadata.invoke_status) == ~s("refused")
    assert Jason.encode!(span.metadata.refusal) == ~s("outside_sandbox")
  end

  # M97 §6.5: a call the home refused before sending anything to a computer
  # (`Computers.Choice`) names why in a closed word, beside the typed
  # pre-execution marker; the computer's name the call carried is content.
  test "tool_span keeps a call the home refused before sending, and its marker" do
    metadata = %{
      tool: "file_read",
      success: false,
      computer_refusal: "away",
      policy_enforcement: %{source: "computers", decision: "deny", phase: "pre_execution"},
      error_code: "computer_away",
      error_summary: "refused before anything was sent to a computer",
      args: %{"path" => "/Users/ines/notes.txt", "computer" => "studio Mac"}
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 0},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata == %{
             computer_refusal: "away",
             policy_enforcement: %{source: "computers", decision: "deny", phase: "pre_execution"}
           }

    assert span.error_info.message == "refused before anything was sent to a computer"
  end

  @invocation_meta %{
    session_id: "inv_inv-mfrgg2lt5vgmy3dpqzt7xk4wha",
    parent_session: "main-41",
    capability: "files",
    op: "read",
    origin: :chat,
    epoch: 3
  }

  # The invocation's run on the computer (M97 §6.2). The opener carries the
  # emitter's allowlist and nothing else: its `duration_ms` is a placeholder
  # zero, not a measurement, and the target never reaches a trace.
  test "computer_invocation_root of the opener carries the allowlist and no status" do
    metadata = Map.put(@invocation_meta, :target, "/Users/ines/Taxes/2025.pdf")

    assert Mapper.computer_invocation_root(:start, metadata, %{duration_ms: 0}) == %{
             metadata: %{
               parent_session: "main-41",
               capability: "files",
               op: "read",
               origin: "chat",
               epoch: 3
             },
             status: nil,
             error_info: nil
           }
  end

  # `ok`, `cancelled` and `refused` close with `:complete`: a refusal is the
  # computer answering, not the run failing, so it carries its word and why,
  # and no error_info.
  test "computer_invocation_root of a refusal names it and is no error" do
    metadata = Map.merge(@invocation_meta, %{status: :refused, refusal: :off})

    root =
      Mapper.computer_invocation_root(:complete, metadata, %{duration_ms: 4, result_bytes: 0})

    assert root.status == "refused"
    assert root.error_info == nil
    assert root.metadata.refusal == "off"
    assert root.metadata.duration_ms == 4
    assert root.metadata.result_bytes == 0
  end

  # `failed`, `timed_out` and `unknown` close with `:error`, which makes the
  # trace filterable as failed; the status is the whole diagnosis it carries.
  test "computer_invocation_root of an error flags it with its status" do
    metadata = Map.put(@invocation_meta, :status, :timed_out)

    root =
      Mapper.computer_invocation_root(:error, metadata, %{duration_ms: 30_000, result_bytes: 0})

    assert root.status == "timed_out"

    assert root.error_info == %{
             exception_type: "ComputerInvocationError",
             message: "timed_out"
           }
  end

  # Live, the words are atoms; replayed from JSONL they are strings. The root
  # reads both alike.
  test "computer_invocation_root reads a replayed row's strings as the live atoms" do
    live = Map.merge(@invocation_meta, %{status: :refused, refusal: :busy})
    replayed = Map.merge(@invocation_meta, %{origin: "chat", status: "refused", refusal: "busy"})
    counts = %{duration_ms: 1, result_bytes: 0}

    assert Mapper.computer_invocation_root(:complete, live, counts) ==
             Mapper.computer_invocation_root(:complete, replayed, counts)
  end

  # M70 §09: a Grok voice call's `fermix_task` function call is one tool span
  # per call the model made, refused and cancelled ones included, and its
  # terminal word and the Fermix task id are what tell them apart. A closed enum
  # and an opaque id; the request the model sent is content and never a field.
  test "tool_span keeps a voice task call's status and task id, and never the request" do
    metadata = %{
      tool: "fermix_task",
      agent: "voice_live",
      success: true,
      status: "cancelled",
      task_id: "task_1",
      action: "cancel",
      request: "book a table for two at 8"
    }

    span =
      Mapper.tool_span(metadata, %{duration_ms: 12},
        trace_id: "t",
        project_name: "fermix",
        ended: @ended
      )

    assert span.metadata == %{status: "cancelled", task_id: "task_1", action: "cancel"}
  end

  test "computer_use_span records the phase inside the session's own run" do
    metadata = %{
      agent: "main",
      session_id: "cua_ab12",
      parent_session: "main-9",
      mode: :host,
      origin: :interactive
    }

    span =
      Mapper.computer_use_span(metadata, %{},
        trace_id: "t",
        parent_span_id: "wrap-1",
        project_name: "fermix",
        ended: @ended,
        phase: :session_pause
      )

    assert span.name == "computer_use:session_pause"
    assert span.type == "general"
    assert span.metadata == %{mode: "host", origin: "interactive"}
  end

  # `Gateway.DraftStream` emits :rotate with duration_us + edit_index; while those
  # keys were unlisted the span carried channel/status only, so three rotations in
  # one turn exported as three indistinguishable spans. `session_id` is not in the
  # allowlist and must still drop — this stays an allowlist, not a passthrough.
  test "stream_span keeps the rotate measurements" do
    metadata = %{channel: "telegram", session_id: "main-1", phase: :rotate, status: :ok}

    span =
      Mapper.stream_span(metadata, %{duration_us: 60_000, edit_index: 3},
        trace_id: "trace-1",
        parent_span_id: "wrap-1",
        project_name: "fermix",
        ended: @ended
      )

    assert span.name == "stream:rotate"
    assert span.type == "tool"
    assert span.parent_span_id == "wrap-1"

    assert span.metadata == %{
             channel: "telegram",
             status: "ok",
             edit_index: 3,
             duration_us: 60_000
           }
  end

  describe "mcp_client_span/3" do
    test "builds a general lifecycle point span from the emitter's allowlist" do
      metadata = %{
        source_id: "plugin:acme",
        plugin: "acme",
        phase: :security_block,
        result: :error,
        error_class: "tool_not_allowed",
        attempt: 2,
        session_id: "main-7"
      }

      span =
        Mapper.mcp_client_span(metadata, %{duration_ms: 12},
          trace_id: "trace-1",
          parent_span_id: "wrap-1",
          project_name: "fermix",
          ended: @ended
        )

      assert span.name == "mcp_client:security_block"
      assert span.type == "general"
      assert span.trace_id == "trace-1"
      assert span.parent_span_id == "wrap-1"
      assert span.start_time == "2026-06-02T12:00:03.188Z"
      assert span.end_time == "2026-06-02T12:00:03.200Z"

      assert span.metadata == %{
               source_id: "plugin:acme",
               plugin: "acme",
               phase: "security_block",
               result: "error",
               error_class: "tool_not_allowed",
               attempt: 2
             }
    end

    # The span builder is the last gate before export: a key it does not name is
    # silently dropped, and that is what must stay true for anything sensitive.
    test "an unlisted metadata key never exports" do
      metadata = %{
        source_id: "plugin:acme",
        phase: :ready,
        result: :ok,
        authorization: "Bearer acme_pat_fakevalue",
        mcp_session_id: "mcp-sess-01JFAKE",
        workspace_id: "ws_fake_0123456789",
        base_url: "https://mcp.acme.example/mcp"
      }

      span =
        Mapper.mcp_client_span(metadata, %{duration_ms: 0},
          trace_id: "t",
          project_name: "fermix",
          ended: @ended
        )

      assert span.metadata == %{source_id: "plugin:acme", phase: "ready", result: "ok"}
      refute String.contains?(inspect(span), "acme_pat_fakevalue")
      refute String.contains?(inspect(span), "mcp-sess")
      refute String.contains?(inspect(span), "ws_fake")
      refute String.contains?(inspect(span), "mcp.acme.example")
    end
  end

  describe "voice_live_span/3" do
    test "builds a general phase point span with the delegation correlation ids" do
      span =
        Mapper.voice_live_span(
          %{
            device_id: "dev-1",
            model: "gpt-live-1",
            voice: "marin",
            connection: "webrtc",
            provider_session_id: "sess_live_abc",
            delegation_id: "dlg_1",
            revision: 2,
            turn_session_id: "voice_delegation_7",
            status: "completed"
          },
          %{duration_ms: 1_200},
          trace_id: "trace-1",
          parent_span_id: "wrap-1",
          project_name: "fermix",
          ended: @ended,
          phase: :delegation_stop
        )

      assert span.name == "voice_live:delegation_stop"
      assert span.type == "general"
      assert span.trace_id == "trace-1"
      assert span.parent_span_id == "wrap-1"
      assert span.metadata.delegation_id == "dlg_1"
      assert span.metadata.revision == 2
      assert span.metadata.turn_session_id == "voice_delegation_7"
      assert span.metadata.status == "completed"
      assert span.metadata.provider_session_id == "sess_live_abc"
      assert span.metadata.model == "gpt-live-1"
      # M117 Stage 3: which connection a GPT Live call opened.
      assert span.metadata.connection == "webrtc"

      # The delegation's elapsed time is the span's own extent, not a dropped
      # measurement: a point span would erase how long the backend turn took.
      assert span.start_time == Mapper.iso(Mapper.start_of(@ended, 1_200))
      assert span.end_time == Mapper.iso(@ended)
      refute Map.has_key?(span.metadata, :server_seq)
    end

    # M56 §4.5: a result shown in the chat is named by its row and sized.
    test "a delegation whose result was shown names the row and its size" do
      span =
        Mapper.voice_live_span(
          %{delegation_id: "dlg_1", status: "completed", server_seq: 42, shown_bytes: 913},
          %{duration_ms: 1_200},
          trace_id: "trace-1",
          parent_span_id: "wrap-1",
          project_name: "fermix",
          ended: @ended,
          phase: :delegation_stop
        )

      assert span.metadata.server_seq == 42
      assert span.metadata.shown_bytes == 913
    end

    # M70 §09: both task engines share the run kind and these phases, so every
    # phase span names the engine and the voice provider it ran on.
    test "a phase span names the engine and provider the call runs on" do
      span =
        Mapper.voice_live_span(
          %{
            engine: "xai_realtime",
            provider: "xai",
            model: "grok-voice-3.0",
            provider_session_id: "sess_grok_1"
          },
          %{},
          trace_id: "trace-1",
          parent_span_id: "wrap-1",
          project_name: "fermix",
          ended: @ended,
          phase: :session_started
        )

      assert span.metadata == %{
               engine: "xai_realtime",
               provider: "xai",
               model: "grok-voice-3.0",
               provider_session_id: "sess_grok_1"
             }
    end

    test "a phase with no duration is a point span and drops absent keys" do
      span =
        Mapper.voice_live_span(
          %{model: "gpt-live-1", reason: "moderation cut the reply"},
          %{},
          trace_id: "trace-1",
          parent_span_id: "wrap-1",
          project_name: "fermix",
          ended: @ended,
          phase: :provider_error
        )

      assert span.name == "voice_live:provider_error"
      assert span.start_time == span.end_time
      assert span.metadata == %{model: "gpt-live-1", reason: "moderation cut the reply"}
    end

    # There is no global metadata allowlist: this builder's key set is the whole
    # contract, and a caption or transcript fragment must never reach a span.
    test "exports no spoken content" do
      span =
        Mapper.voice_live_span(
          %{
            model: "gpt-live-1",
            caption: "my card number is 4111 1111 1111 1111",
            transcript: "book the flight",
            instructions: "You are a live voice companion"
          },
          %{},
          trace_id: "trace-1",
          parent_span_id: "wrap-1",
          project_name: "fermix",
          ended: @ended,
          phase: :session_started
        )

      # The id is a random UUIDv7, whose hex spells "4111" about once in ten
      # thousand spans, so the check reads every field but the id.
      exported = span |> Map.delete(:id) |> inspect()

      refute String.contains?(exported, "4111")
      refute String.contains?(exported, "book the flight")
      refute String.contains?(exported, "live voice companion")
    end
  end

  describe "attachment_save_span/3" do
    test "builds a general span of what one turn kept in the workspace" do
      measurements = %{
        duration_us: 4_000,
        saved: 2,
        failed: 0,
        files: 6,
        bytes: 4_096,
        pruned_files: 3,
        pruned_bytes: 900
      }

      span =
        Mapper.attachment_save_span(
          %{channel: "telegram", session_id: "main-1", outcome: :saved, detail: nil},
          measurements,
          trace_id: "trace-1",
          parent_span_id: "wrap-1",
          project_name: "fermix",
          ended: @ended
        )

      assert span.name == "attachment_save"
      assert span.type == "general"
      assert span.trace_id == "trace-1"
      assert span.parent_span_id == "wrap-1"
      assert span.end_time == "2026-06-02T12:00:03.200Z"
      assert span.start_time == "2026-06-02T12:00:03.196Z"
      refute Map.has_key?(span, :error_info)

      assert span.metadata == %{
               channel: "telegram",
               outcome: "saved",
               saved: 2,
               failed: 0,
               files: 6,
               bytes: 4_096,
               pruned_files: 3,
               pruned_bytes: 900
             }
    end

    test "a save that failed is flagged errored with its sentence" do
      span =
        Mapper.attachment_save_span(
          %{
            channel: "cli",
            session_id: "main-2",
            outcome: :failed,
            detail: "could not write media file: no space left on device"
          },
          %{
            duration_us: 10,
            saved: 0,
            failed: 1,
            files: 0,
            bytes: 0,
            pruned_files: 0,
            pruned_bytes: 0
          },
          trace_id: "t",
          project_name: "fermix",
          ended: @ended
        )

      assert span.metadata.outcome == "failed"

      assert span.error_info == %{
               exception_type: "AttachmentSaveFailed",
               message: "could not write media file: no space left on device"
             }
    end
  end

  describe "context_compaction_span/3" do
    test "builds a general point span carrying the reduction's size change" do
      metadata = %{
        session_id: "main-1",
        parent_session: nil,
        agent: "main",
        iteration: 4,
        level: 1,
        trigger: :budget
      }

      measurements = %{count: 1, results: 3, bytes_before: 350_000, bytes_after: 12_000}

      span =
        Mapper.context_compaction_span(metadata, measurements,
          trace_id: "trace-1",
          parent_span_id: "wrap-1",
          project_name: "fermix",
          ended: @ended
        )

      assert span.name == "context_compaction"
      assert span.type == "general"
      assert span.trace_id == "trace-1"
      assert span.parent_span_id == "wrap-1"
      assert span.project_name == "fermix"
      assert span.start_time == "2026-06-02T12:00:03.200Z"
      assert span.end_time == span.start_time

      # session_id rides the span's placement, not its metadata; `count` is
      # always 1 and says nothing.
      assert span.metadata == %{
               agent: "main",
               iteration: 4,
               level: 1,
               trigger: "budget",
               results: 3,
               bytes_before: 350_000,
               bytes_after: 12_000
             }
    end

    test "an unlisted metadata key never exports" do
      span =
        Mapper.context_compaction_span(
          %{agent: "main", iteration: 1, level: 1, trigger: :recovery, digest: "planted fact"},
          %{count: 1, results: 1, bytes_before: 10, bytes_after: 5},
          trace_id: "t",
          project_name: "fermix",
          ended: @ended
        )

      refute Map.has_key?(span, :parent_span_id)
      assert span.metadata.trigger == "recovery"
      refute String.contains?(inspect(span), "planted fact")
    end
  end

  describe "context_recovery_span/3" do
    test "builds a general point span naming the round and its outcome" do
      metadata = %{
        session_id: "sub-abc",
        parent_session: "main-1",
        agent: "coder",
        iteration: 2,
        round: 3,
        outcome: :refused_again
      }

      span =
        Mapper.context_recovery_span(metadata, %{count: 1},
          trace_id: "trace-1",
          parent_span_id: "wrap-1",
          project_name: "fermix",
          ended: @ended
        )

      assert span.name == "context_recovery"
      assert span.type == "general"
      assert span.trace_id == "trace-1"
      assert span.parent_span_id == "wrap-1"
      assert span.project_name == "fermix"
      assert span.start_time == "2026-06-02T12:00:03.200Z"
      assert span.end_time == span.start_time

      assert span.metadata == %{
               agent: "coder",
               iteration: 2,
               round: 3,
               outcome: "refused_again"
             }
    end

    test "drops absent keys" do
      span =
        Mapper.context_recovery_span(%{iteration: 1, round: 1, outcome: :recovered}, %{count: 1},
          trace_id: "t",
          project_name: "fermix",
          ended: @ended
        )

      assert span.metadata == %{iteration: 1, round: 1, outcome: "recovered"}
    end
  end

  describe "conversation_compaction_span/3" do
    test "builds a general span over the pass's summary call, carrying what it did" do
      metadata = %{
        session_id: "main-7",
        conversation_key: {"telegram", "40417", :root},
        channel: "telegram",
        chat_id: "40417",
        phase: :post_delivery,
        agent: "main",
        trigger: :auto,
        provider: :anthropic,
        model: "claude-sonnet-4-6",
        pass: 2,
        max_passes: 4,
        more?: false
      }

      measurements = %{before_tokens: 61_250, after_tokens: 9_830, duration_us: 1_450_000}

      span =
        Mapper.conversation_compaction_span(metadata, measurements,
          trace_id: "trace-1",
          project_name: "fermix",
          ended: @ended
        )

      assert span.name == "conversation_compaction"
      assert span.type == "general"
      assert span.trace_id == "trace-1"
      # The one span of a trace of its own: it has no parent.
      refute Map.has_key?(span, :parent_span_id)
      assert span.project_name == "fermix"
      assert span.start_time == "2026-06-02T12:00:01.750Z"
      assert span.end_time == "2026-06-02T12:00:03.200Z"

      # Neither the conversation key nor its channel and chat ride the span.
      assert span.metadata == %{
               phase: "post_delivery",
               trigger: "auto",
               pass: 2,
               max_passes: 4,
               more: false,
               before_tokens: 61_250,
               after_tokens: 9_830,
               duration_us: 1_450_000,
               provider: "anthropic",
               model: "claude-sonnet-4-6"
             }

      # The span has random ids, which can hold the same digits.
      refute inspect(span) =~ ~r/\b40417\b/
    end

    test "a /compact pass names its trigger, and no phase or route" do
      span =
        Mapper.conversation_compaction_span(
          %{trigger: :forced, pass: 1, max_passes: 4, more?: true, agent: "main"},
          %{before_tokens: 80_000, after_tokens: 52_000, duration_us: 900},
          trace_id: "t",
          project_name: "fermix",
          ended: @ended
        )

      refute Map.has_key?(span, :parent_span_id)

      assert span.metadata == %{
               trigger: "forced",
               pass: 1,
               max_passes: 4,
               more: true,
               before_tokens: 80_000,
               after_tokens: 52_000,
               duration_us: 900
             }
    end
  end

  describe "conversation_compaction_skipped_span/3" do
    test "builds a general point span naming why the pass committed nothing" do
      span =
        Mapper.conversation_compaction_skipped_span(
          %{session_id: "main-7", phase: :preflight, agent: "main", reason: :stale_history},
          %{count: 1},
          trace_id: "trace-1",
          project_name: "fermix",
          ended: @ended
        )

      assert span.name == "conversation_compaction_skipped"
      assert span.type == "general"
      refute Map.has_key?(span, :parent_span_id)
      assert span.start_time == "2026-06-02T12:00:03.200Z"
      assert span.end_time == span.start_time
      assert span.metadata == %{phase: "preflight", reason: "stale_history"}
    end

    test "a provider's reason is told as the term it is" do
      span =
        Mapper.conversation_compaction_skipped_span(
          %{
            phase: :post_delivery,
            reason: {:http_error, 529},
            conversation_key: {"telegram", "40417", :root}
          },
          %{count: 1},
          trace_id: "t",
          project_name: "fermix",
          ended: @ended
        )

      assert span.metadata == %{phase: "post_delivery", reason: "{:http_error, 529}"}
    end
  end
end
