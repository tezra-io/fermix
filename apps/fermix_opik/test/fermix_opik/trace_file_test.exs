defmodule FermixOpik.TraceFileTest do
  use ExUnit.Case, async: true

  alias FermixOpik.Aggregation
  alias FermixOpik.TraceFile

  test "normalizes an llm_call row into a provider.call event with usage" do
    row = %{
      "ts" => "2026-06-02T12:00:00.000Z",
      "type" => "llm_call",
      "agent" => "main",
      "duration_ms" => 900,
      "provider" => "openai",
      "model" => "gpt-5",
      "status" => "ok",
      "session_id" => "main-1",
      "speed" => "fast",
      "tokens" => %{"prompt" => 40, "completion" => 8}
    }

    assert {[:fermix, :provider, :call], %{duration_ms: 900}, meta} =
             TraceFile.normalize("llm_call", row)

    assert meta.session_id == "main-1"
    assert meta.model == "gpt-5"
    assert meta.speed == "fast"
    assert meta.tokens == %{prompt: 40, completion: 8}
  end

  test "normalizes agent_event rows by their event name" do
    base = %{"ts" => "2026-06-02T12:00:00.000Z", "type" => "agent_event"}

    assert {[:fermix, :agent, :start], %{}, %{session_id: "s", parent_session: "main-1"}} =
             TraceFile.normalize(
               "agent_event",
               Map.merge(base, %{
                 "event" => "agent_start",
                 "session_id" => "s",
                 "parent_session" => "main-1"
               })
             )

    assert {[:fermix, :job, :run_start], %{}, meta} =
             TraceFile.normalize(
               "agent_event",
               Map.merge(base, %{
                 "event" => "job_run_start",
                 "job_id" => "j",
                 "session_id" => "cron_j_1"
               })
             )

    assert meta.job_id == "j"
  end

  # M60 §9.6: a cue run's bookends name its watcher and the delivery it held.
  test "a cue run's job rows keep its trigger, watcher and delivery" do
    base = %{
      "ts" => "2026-06-02T12:00:00.000Z",
      "type" => "agent_event",
      "job_id" => "j",
      "session_id" => "cron_j_20261017_120000_a1b2c3",
      "trigger" => "cue",
      "watcher_id" => "cwt_1",
      "delivery_id" => 17
    }

    for event <- ["job_run_start", "job_run_complete", "job_run_error"] do
      assert {_name, _measurements, meta} =
               TraceFile.normalize("agent_event", Map.put(base, "event", event))

      assert meta.watcher_id == "cwt_1", "#{event} dropped watcher_id"
      assert meta.delivery_id == 17, "#{event} dropped delivery_id"
    end

    assert {_name, _measurements, %{trigger: "cue"}} =
             TraceFile.normalize("agent_event", Map.put(base, "event", "job_run_start"))
  end

  # M106 §5.3: a replayed failure still says whether the run is run again.
  test "a job_run_error row keeps its retry" do
    row = %{
      "ts" => "2026-11-20T07:00:50.000Z",
      "type" => "agent_event",
      "event" => "job_run_error",
      "job_id" => "j",
      "session_id" => "cron_j_20261120_070000_d4e5f6",
      "status" => "error",
      "retry_disposition" => "retry",
      "retry_attempts" => 2,
      "retry_at" => "2026-11-20T07:02:50.000000Z"
    }

    assert {[:fermix, :job, :run_error], _measurements, meta} =
             TraceFile.normalize("agent_event", row)

    assert {meta.retry_disposition, meta.retry_attempts, meta.retry_at} ==
             {"retry", 2, "2026-11-20T07:02:50.000000Z"}
  end

  # M106 §5.4: a replayed failure names its heal, and a heal row replays as
  # the heal's own event.
  test "a job_run_error row keeps its heal, and a job_heal row is the heal's event" do
    failed = %{
      "ts" => "2026-11-20T07:10:00.000Z",
      "type" => "agent_event",
      "event" => "job_run_error",
      "job_id" => "j",
      "session_id" => "cron_j_20261120_071000_d4e5f6",
      "status" => "timeout",
      "heal" => "joined",
      "heal_id" => "jhl_0a1b"
    }

    assert {[:fermix, :job, :run_error], _measurements, meta} =
             TraceFile.normalize("agent_event", failed)

    assert {meta.heal, meta.heal_id} == {"joined", "jhl_0a1b"}

    heal = %{
      "ts" => "2026-11-20T07:30:00.000Z",
      "type" => "agent_event",
      "event" => "job_heal",
      "agent" => "scheduled:j",
      "phase" => "delivered",
      "heal_id" => "jhl_0a1b",
      "job_id" => "j",
      "platform" => "telegram"
    }

    assert {[:fermix, :job, :heal], %{count: 1}, heal_meta} =
             TraceFile.normalize("agent_event", heal)

    assert {heal_meta.phase, heal_meta.heal_id, heal_meta.platform} ==
             {"delivered", "jhl_0a1b", "telegram"}
  end

  # M106 §5.5 (stage S3): a heal's decision and a heal run's bookends replay
  # as their own events, with what correlates them.
  test "job_heal_run rows replay as the heal run's bookends, and a decision keeps its words" do
    base = %{
      "ts" => "2031-03-04T07:30:00.000Z",
      "type" => "agent_event",
      "agent" => "job_heal:j",
      "session_id" => "heal_j_20310304_073000_a1b2c3",
      "parent_session" => "cron_j_20310304_071000_d4e5f6",
      "heal_id" => "jhl_0a1b",
      "job_id" => "j",
      "run_id" => "run-4"
    }

    assert {[:fermix, :job, :heal_run_start], _m, start} =
             TraceFile.normalize(
               "agent_event",
               Map.merge(base, %{"event" => "job_heal_run_start", "max_duration_ms" => 120_000})
             )

    assert {start.session_id, start.parent_session, start.heal_id, start.max_duration_ms} ==
             {"heal_j_20310304_073000_a1b2c3", "cron_j_20310304_071000_d4e5f6", "jhl_0a1b",
              120_000}

    assert {[:fermix, :job, :heal_run_complete], %{duration_ms: 900}, complete} =
             TraceFile.normalize(
               "agent_event",
               Map.merge(base, %{
                 "event" => "job_heal_run_complete",
                 "duration_ms" => 900,
                 "decision" => "tell"
               })
             )

    assert complete.decision == "tell"

    assert {[:fermix, :job, :heal_run_error], _m, error} =
             TraceFile.normalize(
               "agent_event",
               Map.merge(base, %{
                 "event" => "job_heal_run_error",
                 "duration_ms" => 120_000,
                 "status" => "timeout",
                 "error" => "wall-clock timeout"
               })
             )

    assert {error.status, error.error} == {"timeout", "wall-clock timeout"}

    decided = %{
      "ts" => "2031-03-04T07:31:00.000Z",
      "type" => "agent_event",
      "event" => "job_heal",
      "agent" => "scheduled:j",
      "phase" => "decided",
      "heal_id" => "jhl_0a1b",
      "decision" => "tell",
      "requested" => "raise_limit",
      "refusal" => "not_upward",
      "read_outside" => true
    }

    assert {[:fermix, :job, :heal], _m, heal_meta} = TraceFile.normalize("agent_event", decided)

    assert {heal_meta.decision, heal_meta.requested, heal_meta.refusal, heal_meta.read_outside} ==
             {"tell", "raise_limit", "not_upward", true}

    answered = %{
      "ts" => "2031-03-04T09:00:00.000Z",
      "type" => "agent_event",
      "event" => "job_heal",
      "agent" => "scheduled:j",
      "phase" => "answered",
      "heal_id" => "jhl_0a1b",
      "decision" => "propose",
      "answer" => "leave",
      "applied" => false
    }

    assert {[:fermix, :job, :heal], _m, answer_meta} =
             TraceFile.normalize("agent_event", answered)

    assert {answer_meta.phase, answer_meta.answer, answer_meta.applied} ==
             {"answered", "leave", false}
  end

  test "a job_run_complete row carries its tool failure count" do
    row = %{
      "ts" => "2026-06-02T12:00:00.000Z",
      "type" => "agent_event",
      "event" => "job_run_complete",
      "job_id" => "j",
      "session_id" => "cron_j_1",
      "duration_ms" => 900,
      "iterations" => 4,
      "total_tokens" => 64_245,
      "tool_failures" => 2
    }

    assert {[:fermix, :job, :run_complete], measurements, _meta} =
             TraceFile.normalize("agent_event", row)

    assert measurements.tool_failures == 2
  end

  test "skips non-trace rows" do
    assert :skip = TraceFile.normalize("channel_msg", %{"ts" => "x"})
    assert :skip = TraceFile.normalize("agent_event", %{"event" => "prompt_context"})
  end

  test "tool_exec normalize keeps the browser safe diagnostics and error pair" do
    row = %{
      "ts" => "2026-06-02T12:00:00.000Z",
      "type" => "tool_exec",
      "tool" => "browser",
      "agent" => "main",
      "success" => false,
      "duration_ms" => 12,
      "action" => "click",
      "kind" => "interaction",
      "profile" => "default",
      "url" => "https://example.com/x",
      "target_ref" => "ref-1",
      "selector" => "#go",
      "error_code" => "timeout",
      "error_summary" => "navigation timed out"
    }

    assert {[:fermix, :tool, :exec], %{duration_ms: 12}, meta} =
             TraceFile.normalize("tool_exec", row)

    assert meta.profile == "default"
    assert meta.url == "https://example.com/x"
    assert meta.target_ref == "ref-1"
    assert meta.selector == "#go"
    assert meta.error_code == "timeout"
    assert meta.error_summary == "navigation timed out"
  end

  test "tool_exec normalize keeps a held call's gate label and pre-execution marker" do
    marker = %{"source" => "access_gate", "decision" => "confirm", "phase" => "pre_execution"}

    row = %{
      "ts" => "2026-06-02T12:00:00.000Z",
      "type" => "tool_exec",
      "tool" => "shell",
      "agent" => "main",
      "success" => false,
      "duration_ms" => 0,
      "access_gate" => "held_this_chat",
      "access_intent" => "3d5a37f90059b2bc",
      "policy_enforcement" => marker,
      "error_code" => "held_this_chat",
      "error_summary" => "held by the access gate for the owner's confirmation"
    }

    assert {[:fermix, :tool, :exec], %{duration_ms: 0}, meta} =
             TraceFile.normalize("tool_exec", row)

    assert meta.access_gate == "held_this_chat"
    assert meta.access_intent == "3d5a37f90059b2bc"
    assert meta.policy_enforcement == marker
    assert meta.error_code == "held_this_chat"
  end

  test "tool_exec normalize keeps a mandate decision's record" do
    row = %{
      "ts" => "2026-06-02T12:00:00.000Z",
      "type" => "tool_exec",
      "tool" => "google_calendar_create_event",
      "agent" => "main",
      "success" => false,
      "duration_ms" => 0,
      "access_gate" => "mandate_disabled",
      "validator" => "none",
      "mandate_call_id" => "mc_1",
      "mandate_reason" => "the mandate is switched off (enabled = false)"
    }

    assert {[:fermix, :tool, :exec], _measurements, meta} =
             TraceFile.normalize("tool_exec", row)

    assert meta.validator == "none"
    assert meta.mandate_call_id == "mc_1"
    assert meta.mandate_reason == "the mandate is switched off (enabled = false)"
  end

  # ExUnit owns this directory: it clears and recreates it per test, so the
  # test needs no cleanup call of its own. FermixTestSupport.SafeRm — the
  # repo's guarded alternative to a bare File.rm_rf! in test/ — is compiled
  # only into fermix_core, so it is not reachable from this app.
  @tag :tmp_dir
  test "read_events reads a day directory and feeds the aggregator end to end", %{tmp_dir: dir} do
    day = Path.join(dir, "2026-06-02")
    File.mkdir_p!(day)

    write(day, "llm_call.jsonl", [
      %{
        ts: "2026-06-02T12:00:00.100Z",
        type: "llm_call",
        agent: "main",
        duration_ms: 100,
        provider: "openai",
        model: "gpt-5",
        status: "ok",
        session_id: "main-1",
        tokens: %{prompt: 5, completion: 2}
      }
    ])

    write(day, "agent_event.jsonl", [
      %{
        ts: "2026-06-02T12:00:00.300Z",
        type: "agent_event",
        event: "turn_complete",
        agent: "main",
        session_id: "main-1",
        channel: "telegram",
        chat_id: "c",
        iterations: 1,
        total_tokens: 7
      }
    ])

    events = TraceFile.read_events(dir)
    # sorted by ts: llm_call first, then turn_complete
    assert [{[:fermix, :provider, :call], _, _, _}, {[:fermix, :agent, :message], _, _, _}] =
             events

    agg = Aggregation.new(project: "fermix", ttl_ms: 1_000_000)

    {_agg, closed} =
      Enum.reduce(events, {agg, []}, fn {ev, meas, meta, at}, {a, acc} ->
        {a, new} =
          Aggregation.apply_event(a, ev, meas, meta, %{
            at: at,
            mono: DateTime.to_unix(at, :microsecond)
          })

        {a, acc ++ new}
      end)

    assert [%{trace: trace, spans: spans}] = closed
    assert trace.name == "agent:main"
    assert Enum.any?(spans, &(&1[:type] == "llm"))
  end

  # An Always On server writes a record with bodies twice (M75 L20): without
  # them to `<type>.jsonl` and whole to `<type>.bodies.jsonl`, kept about a day.
  # A replay of its traces reads each record once, from its own file.
  @tag :tmp_dir
  test "read_events replays a server's day once, without its bodies file", %{tmp_dir: dir} do
    day = Path.join(dir, "2026-10-28")
    File.mkdir_p!(day)

    record = %{
      ts: "2026-10-28T09:00:00.100Z",
      type: "llm_call",
      agent: "main",
      duration_ms: 80,
      provider: "anthropic",
      model: "claude-opus-4-1",
      status: "ok",
      session_id: "main-3",
      tokens: %{prompt: 40, completion: 9}
    }

    write(day, "llm_call.jsonl", [record])
    write(day, "llm_call.bodies.jsonl", [Map.put(record, :output, "Three days in Porto.")])

    assert [{[:fermix, :provider, :call], %{duration_ms: 80}, meta, _at}] =
             TraceFile.read_events(dir)

    assert meta.session_id == "main-3"
    refute Map.has_key?(meta, :output)
  end

  test "normalizes realtime agent_event rows into realtime events" do
    base = %{"ts" => "2026-06-02T12:00:00.000Z", "type" => "agent_event"}

    assert {[:fermix, :realtime, :call_start], %{}, start_meta} =
             TraceFile.normalize(
               "agent_event",
               Map.merge(base, %{
                 "event" => "realtime_call_start",
                 "session_id" => "session:1",
                 "agent" => "realtime",
                 "model" => "gpt-realtime-2",
                 "voice" => "marin",
                 "device_id" => "dev-1",
                 "endpoint" => "desktop"
               })
             )

    assert start_meta.session_id == "session:1"
    assert start_meta.model == "gpt-realtime-2"
    assert start_meta.endpoint == "desktop"

    assert {[:fermix, :realtime, :call_stop], %{}, _stop_meta} =
             TraceFile.normalize(
               "agent_event",
               Map.merge(base, %{"event" => "realtime_call_stop", "session_id" => "session:1"})
             )
  end

  test "realtime_call_stop normalize reconstructs the final usage measurements" do
    base = %{"ts" => "2026-06-02T12:00:00.000Z", "type" => "agent_event"}

    assert {[:fermix, :realtime, :call_stop], measurements, meta} =
             TraceFile.normalize(
               "agent_event",
               Map.merge(base, %{
                 "event" => "realtime_call_stop",
                 "session_id" => "session:1",
                 "input_audio_ms" => 2400,
                 "input_audio_tokens" => 24,
                 "estimated_cost_cents" => 0.0768,
                 "reported_cost_cents" => 0.0
               })
             )

    assert measurements == %{
             input_audio_ms: 2400,
             input_audio_tokens: 24,
             estimated_cost_cents: 0.0768,
             reported_cost_cents: 0.0
           }

    assert meta.session_id == "session:1"
  end

  # A Live call's whole record in the JSONL is these six rows: replay has to
  # rebuild every one of them, including the `parent_session` that is the only
  # link between a call and the backend turns it delegated.
  test "normalizes every voice_live agent_event row back into its event" do
    base = %{"ts" => "2026-09-12T12:00:00.000Z", "type" => "agent_event"}

    phases = [
      {"voice_live_call_start", :call_start},
      {"voice_live_session_started", :session_started},
      {"voice_live_delegation_start", :delegation_start},
      {"voice_live_delegation_stop", :delegation_stop},
      {"voice_live_provider_error", :provider_error},
      {"voice_live_call_stop", :call_stop},
      {"voice_live_phone_detached", :phone_detached},
      {"voice_live_phone_resumed", :phone_resumed}
    ]

    for {row_event, phase} <- phases do
      row =
        Map.merge(base, %{
          "event" => row_event,
          "session_id" => "voice_live:1",
          "parent_session" => "main-4",
          "agent" => "voice_live",
          "engine" => "openai_live",
          "provider" => "openai",
          "device_id" => "dev-1",
          "model" => "gpt-live-1",
          "voice" => "marin",
          "connection" => "webrtc",
          "provider_session_id" => "sess_live_abc",
          "delegation_id" => "dlg_1",
          "revision" => 1,
          "turn_session_id" => "voice_delegation_7",
          "status" => "completed",
          "reason" => "call_stop",
          "endpoint" => "phone:0d7f6a52",
          "duration_ms" => 1_250
        })

      assert {[:fermix, :voice_live, ^phase], meas, meta} =
               TraceFile.normalize("agent_event", row)

      assert meta.session_id == "voice_live:1"
      assert meta.parent_session == "main-4"
      assert meta.engine == "openai_live"
      assert meta.provider == "openai"
      assert meta.turn_session_id == "voice_delegation_7"
      assert meta.endpoint == "phone:0d7f6a52"
      assert meta.connection == "webrtc"
      assert meas.duration_ms == 1_250
    end
  end

  # M70 §09: a Grok call's whole record, as the daemon writes it — the six
  # voice_live rows naming their engine and provider, the `fermix_task` tool
  # rows and the per-response llm_call row on the call's session, and the
  # backend turn under its own `voice_delegation_<n>` session. Replay must
  # rebuild one root that still says which engine ran it and what it cost.
  @tag :tmp_dir
  test "a Grok call's rows replay into one root with its engine and ledger", %{tmp_dir: dir} do
    day = Path.join(dir, "2026-10-17")
    File.mkdir_p!(day)

    call = %{
      type: "agent_event",
      agent: "voice_live",
      session_id: "voice_live:3",
      engine: "xai_realtime",
      provider: "xai",
      model: "grok-voice-3.0",
      voice: "eve",
      device_id: "dev-1"
    }

    task = %{delegation_id: "task_1", revision: 1, turn_session_id: "voice_delegation_9"}

    write(day, "agent_event.jsonl", [
      Map.merge(call, %{
        ts: "2026-10-17T09:00:00.000Z",
        event: "voice_live_call_start",
        max_duration_ms: 900_000
      }),
      Map.merge(call, %{
        ts: "2026-10-17T09:00:01.000Z",
        event: "voice_live_session_started",
        provider_session_id: "sess_grok_1"
      }),
      call
      |> Map.merge(task)
      |> Map.merge(%{ts: "2026-10-17T09:00:02.000Z", event: "voice_live_delegation_start"}),
      call
      |> Map.merge(task)
      |> Map.merge(%{
        ts: "2026-10-17T09:00:04.000Z",
        event: "voice_live_delegation_stop",
        status: "completed",
        duration_ms: 1_800
      }),
      Map.merge(call, %{
        ts: "2026-10-17T09:01:00.000Z",
        event: "voice_live_call_stop",
        reason: "call_stop",
        voice_seconds: 60.0,
        voice_cost_millicents: 9_200,
        voice_text_items: 3,
        backend_turns: 1,
        accounting_complete: 0,
        user_turns: 2,
        generation_latency_ms_median: 640,
        generation_latency_ms_max: 900,
        audible_latency_ms_median: 820,
        audible_latency_ms_max: 1_100
      })
    ])

    write(day, "llm_call.jsonl", [
      %{
        ts: "2026-10-17T09:00:03.000Z",
        type: "llm_call",
        agent: "main",
        session_id: "voice_delegation_9",
        parent_session: "voice_live:3",
        duration_ms: 900,
        provider: "anthropic",
        model: "claude-opus-4-8",
        status: "ok",
        tokens: %{prompt: 120, completion: 40, total: 160}
      },
      %{
        ts: "2026-10-17T09:00:05.000Z",
        type: "llm_call",
        agent: "voice_live",
        session_id: "voice_live:3",
        duration_ms: 700,
        provider: "xai",
        model: "grok-voice-3.0",
        status: "ok",
        tokens: %{prompt: 310, completion: 52, total: 362}
      }
    ])

    write(day, "tool_exec.jsonl", [
      %{
        ts: "2026-10-17T09:00:04.500Z",
        type: "tool_exec",
        tool: "fermix_task",
        agent: "voice_live",
        session_id: "voice_live:3",
        success: true,
        duration_ms: 2_400,
        status: "completed",
        task_id: "task_1",
        action: "submit"
      }
    ])

    events = TraceFile.read_events(dir)

    assert {_event, stop_meas, stop_meta, _at} =
             Enum.find(events, &match?({[:fermix, :voice_live, :call_stop], _, _, _}, &1))

    assert stop_meas == %{
             voice_seconds: 60.0,
             voice_cost_millicents: 9_200,
             voice_text_items: 3,
             backend_turns: 1,
             accounting_complete: 0,
             user_turns: 2,
             generation_latency_ms_median: 640,
             generation_latency_ms_max: 900,
             audible_latency_ms_median: 820,
             audible_latency_ms_max: 1_100
           }

    assert stop_meta.engine == "xai_realtime"
    assert stop_meta.provider == "xai"

    {_agg, closed} = replay(events)

    assert [%{trace: trace, spans: spans}] = closed
    assert trace.name == "voice_live:3"
    assert trace.metadata.engine == "xai_realtime"
    assert trace.metadata.provider == "xai"
    assert trace.metadata.model == "grok-voice-3.0"
    assert trace.metadata.voice_text_items == 3
    assert trace.metadata.accounting_complete == 0
    assert trace.metadata.user_turns == 2
    assert trace.metadata.audible_latency_ms_max == 1_100

    root = Enum.find(spans, &(&1.name == "voice_live:3"))
    started = Enum.find(spans, &(&1.name == "voice_live:session_started"))
    assert started.metadata.engine == "xai_realtime"
    assert started.metadata.provider == "xai"

    delegation = Enum.find(spans, &(&1.name == "voice_delegation_9"))
    assert delegation.parent_span_id == root.id

    grok = Enum.find(spans, &(&1.name == "llm:grok-voice-3.0"))
    assert grok.parent_span_id == root.id
    assert grok.provider == "xai"

    tool = Enum.find(spans, &(&1.name == "fermix_task"))
    assert tool.parent_span_id == root.id
    assert tool.metadata == %{status: "completed", task_id: "task_1", action: "submit"}
  end

  test "voice_live_call_stop normalize reconstructs the numeric ledger" do
    base = %{"ts" => "2026-09-12T12:00:00.000Z", "type" => "agent_event"}

    assert {[:fermix, :voice_live, :call_stop], measurements, meta} =
             TraceFile.normalize(
               "agent_event",
               Map.merge(base, %{
                 "event" => "voice_live_call_stop",
                 "session_id" => "voice_live:1",
                 "voice_seconds" => 62,
                 "voice_cost_millicents" => 5_167,
                 "backend_turns" => 2,
                 "accounting_complete" => 1,
                 "reason" => "max_session_duration"
               })
             )

    assert measurements == %{
             voice_seconds: 62,
             voice_cost_millicents: 5_167,
             backend_turns: 2,
             accounting_complete: 1
           }

    assert meta.reason == "max_session_duration"
  end

  # A pre-ledger row replays with no measurements rather than fabricated zeros:
  # a measured 0 cent call and an unaccounted one price differently.
  test "a voice_live row without the ledger replays with empty measurements" do
    base = %{"ts" => "2026-09-12T12:00:00.000Z", "type" => "agent_event"}

    assert {[:fermix, :voice_live, :call_stop], %{}, _meta} =
             TraceFile.normalize(
               "agent_event",
               Map.merge(base, %{
                 "event" => "voice_live_call_stop",
                 "session_id" => "voice_live:1"
               })
             )
  end

  # M91: an accessory call's link row replays its counters and the closed words
  # that say whose call it was and why it ended; nothing else rides it.
  test "an accessory_call_link row replays its counters under the call's session" do
    row = %{
      "ts" => "2026-11-07T12:00:00.000Z",
      "type" => "agent_event",
      "event" => "accessory_call_link",
      "agent" => "accessory:abc",
      "session_id" => "voice_live:3",
      "endpoint" => "accessory:abc",
      "engine" => "openai_live",
      "source" => "head_swipe",
      "reason" => "end_request",
      "mic_frames" => 120,
      "speaker_bytes" => 48_000,
      "duration_ms" => 3_000,
      "mic_frames_before_live" => 0,
      "interrupts" => 1,
      "interrupt_played_ms_last" => 340,
      "interrupt_played_ms_total" => 340,
      "robot_crc_errors" => 0,
      "robot_spk_underflows" => 2,
      "mic_rms_max" => 2_400,
      "mic_rms_mean" => 610,
      "mic_chunks_silent" => 4,
      "robot_mic_rms" => 238,
      "robot_mic_peak" => 911,
      "robot_ref_rms" => 4,
      "robot_ref_peak" => 17,
      "robot_out_rms" => 702,
      "robot_out_peak" => 2_655
    }

    assert {[:fermix, :accessory, :call_link], measurements, meta} =
             TraceFile.normalize("agent_event", row)

    assert measurements == %{
             mic_frames: 120,
             speaker_bytes: 48_000,
             duration_ms: 3_000,
             mic_frames_before_live: 0,
             interrupts: 1,
             interrupt_played_ms_last: 340,
             interrupt_played_ms_total: 340,
             robot_crc_errors: 0,
             robot_spk_underflows: 2,
             mic_rms_max: 2_400,
             mic_rms_mean: 610,
             mic_chunks_silent: 4,
             robot_mic_rms: 238,
             robot_mic_peak: 911,
             robot_ref_rms: 4,
             robot_ref_peak: 17,
             robot_out_rms: 702,
             robot_out_peak: 2_655
           }

    assert meta.session_id == "voice_live:3"
    assert meta.endpoint == "accessory:abc"
    assert meta.reason == "end_request"
  end

  test "a voice_live_delegation_stop row replays its duration measurement" do
    base = %{"ts" => "2026-09-12T12:00:00.000Z", "type" => "agent_event"}

    assert {[:fermix, :voice_live, :delegation_stop], %{duration_ms: 1_200}, meta} =
             TraceFile.normalize(
               "agent_event",
               Map.merge(base, %{
                 "event" => "voice_live_delegation_stop",
                 "session_id" => "voice_live:1",
                 "delegation_id" => "dlg_1",
                 "status" => "failed",
                 "duration_ms" => 1_200
               })
             )

    assert meta.status == "failed"

    # M56 §4.5: a result shown in the chat replays its row and its size.
    assert {_event, _measurements, shown} =
             TraceFile.normalize(
               "agent_event",
               Map.merge(base, %{
                 "event" => "voice_live_delegation_stop",
                 "session_id" => "voice_live:1",
                 "status" => "completed",
                 "server_seq" => 42,
                 "shown_bytes" => 913
               })
             )

    assert shown.server_seq == 42
    assert shown.shown_bytes == 913
  end

  # A computer-use session's whole record in the JSONL is these five rows, and
  # replay has to rebuild every one of them — including `parent_session`, which
  # is the only link back to the turn that opened the session.
  test "normalizes every computer_use agent_event row back into its event" do
    base = %{"ts" => "2026-09-19T12:00:00.000Z", "type" => "agent_event"}

    verbs = [
      {"computer_use_session_start", :session_start},
      {"computer_use_session_complete", :session_complete},
      {"computer_use_session_error", :session_error},
      {"computer_use_session_pause", :session_pause},
      {"computer_use_session_resume", :session_resume}
    ]

    for {row_event, verb} <- verbs do
      row =
        Map.merge(base, %{
          "event" => row_event,
          "session_id" => "cua_ab12",
          "parent_session" => "main-9",
          "agent" => "main",
          "mode" => "host",
          "origin" => "interactive"
        })

      assert {[:fermix, :computer_use, ^verb], _meas, meta} =
               TraceFile.normalize("agent_event", row)

      assert meta.session_id == "cua_ab12"
      assert meta.parent_session == "main-9"
      assert meta.mode == "host"
      assert meta.origin == "interactive"
    end
  end

  test "a computer_use_session_complete row replays its action and duration counts" do
    base = %{"ts" => "2026-09-19T12:00:00.000Z", "type" => "agent_event"}

    assert {[:fermix, :computer_use, :session_complete], measurements, meta} =
             TraceFile.normalize(
               "agent_event",
               Map.merge(base, %{
                 "event" => "computer_use_session_complete",
                 "session_id" => "cua_ab12",
                 "actions" => 7,
                 "duration_ms" => 4_200
               })
             )

    assert measurements == %{actions: 7, duration_ms: 4_200}
    assert meta.session_id == "cua_ab12"
  end

  test "a computer_use_session_error row replays the bounded reason" do
    base = %{"ts" => "2026-09-19T12:00:00.000Z", "type" => "agent_event"}

    assert {[:fermix, :computer_use, :session_error], %{}, meta} =
             TraceFile.normalize(
               "agent_event",
               Map.merge(base, %{
                 "event" => "computer_use_session_error",
                 "session_id" => "cua_ab12",
                 "reason" => "{:sidecar_exited, 1}"
               })
             )

    assert meta.reason == "{:sidecar_exited, 1}"
  end

  # The computer-use run is its own root, so these two keys are the only link
  # from a replayed action back to the session that performed it. The screen
  # snippet must still drop: this stays an allowlist, not a passthrough.
  test "tool_exec normalize keeps the computer-use session id and outcome" do
    row = %{
      "ts" => "2026-09-19T12:00:00.000Z",
      "type" => "tool_exec",
      "tool" => "computer_use",
      "agent" => "main",
      "session_id" => "main-9",
      "success" => true,
      "duration_ms" => 40,
      "action" => "click",
      "cu_session" => "cua_ab12",
      "outcome" => "performed_unverified",
      # Coexistence (V3 R0): what the arbiter did about a present human.
      "courtesy" => "deferred",
      # Addressing (M42 slice 3): how stale the image the action aimed at was, and
      # the code when it named no addressable one.
      "observation_age_ms" => 5_100,
      "geometry_refusal" => "expired_observation",
      # References (M42 slice 4): which mechanism the input went out by, and what
      # the helper observed of it.
      "input_method" => "ax",
      "effect" => "verified",
      # The check (M42 slice 6): which evidence came back, whether the view it
      # acted in changed, and what each phase of it cost.
      "check_kind" => "image",
      "check_changed" => false,
      "cu_input_ms" => 12,
      "cu_settle_ms" => 180,
      "cu_capture_ms" => 40,
      "cu_encode_ms" => 9,
      # Bound windows (M42 slice 5): what the action was pointed at, and how it
      # reached the screen.
      "target_kind" => "window",
      "cu_mode" => "background",
      # Protocol 12 (M86 P2): the verb, the open surfaces, the walk's cut and cost.
      "cu_verb" => "toggle",
      "cu_surfaces_count" => 1,
      "cu_truncated" => "time",
      "cu_ax_messages" => 57,
      "title" => "Inbox (3) — work@example.com",
      "value" => "hunter2",
      "screen_text" => "Transfer $4,000 to account 12345"
    }

    assert {[:fermix, :tool, :exec], %{duration_ms: 40}, meta} =
             TraceFile.normalize("tool_exec", row)

    assert meta.cu_session == "cua_ab12"
    assert meta.outcome == "performed_unverified"
    assert meta.observation_age_ms == 5_100
    assert meta.geometry_refusal == "expired_observation"
    assert meta.input_method == "ax"
    assert meta.effect == "verified"
    assert meta.check_kind == "image"
    assert meta.check_changed == false
    assert meta.cu_input_ms == 12
    assert meta.cu_settle_ms == 180
    assert meta.cu_capture_ms == 40
    assert meta.cu_encode_ms == 9
    assert meta.target_kind == "window"
    assert meta.cu_mode == "background"
    assert meta.cu_verb == "toggle"
    assert meta.cu_surfaces_count == 1
    assert meta.cu_truncated == "time"
    assert meta.cu_ax_messages == 57
    assert meta.courtesy == "deferred"
    refute Map.has_key?(meta, :title), "a window title is content, not a row field"
    refute Map.has_key?(meta, :value), "the value a set_value carried is content, not a row field"
    refute Map.has_key?(meta, :screen_text)
  end

  # Window control (M119 section 12): a replayed `computer_task` row keeps its
  # engine-dispatched mark, status, reason, counts and durations, and never
  # the instruction or a label.
  test "a computer_task exec keeps its window-control facts and drops its content" do
    row = %{
      "tool" => "computer_task",
      "success" => false,
      "duration_ms" => 60,
      "session_id" => "voice_delegation_7",
      "cu_session" => "cua_ab12",
      "dispatched_by" => "engine",
      "ct_status" => "partial",
      "ct_reason" => "not_found",
      "ct_goals" => 3,
      "ct_done" => 1,
      "ct_reads" => 4,
      "ct_writes" => 1,
      "ct_refusals" => 0,
      "ct_verifications" => 1,
      "ct_stops" => 0,
      "ct_read_ms" => 31,
      "ct_write_ms" => 12,
      "ct_any_input" => true,
      "ct_last_dispatch" => "not_sent",
      "ct_planner" => "openrouter_qwen_4_35b",
      "ct_planner_ms" => 840,
      "instruction" => "Open Layout and turn on Rulers",
      "label" => "Rulers"
    }

    assert {[:fermix, :tool, :exec], %{duration_ms: 60}, meta} =
             TraceFile.normalize("tool_exec", row)

    assert meta.dispatched_by == "engine"
    assert meta.ct_status == "partial"
    assert meta.ct_reason == "not_found"
    assert {meta.ct_goals, meta.ct_done, meta.ct_reads, meta.ct_writes} == {3, 1, 4, 1}
    assert {meta.ct_refusals, meta.ct_verifications, meta.ct_stops} == {0, 1, 0}
    assert {meta.ct_read_ms, meta.ct_write_ms} == {31, 12}
    assert meta.ct_any_input == true
    assert meta.ct_last_dispatch == "not_sent"
    # M119 S6b: who read the command, and what the planner model's call took.
    assert {meta.ct_planner, meta.ct_planner_ms} == {"openrouter_qwen_4_35b", 840}
    refute Map.has_key?(meta, :instruction)
    refute Map.has_key?(meta, :label)
  end

  # M119 P13: a task that ended `helper_failed` names the helper's code, a
  # fixed protocol word, so the vague bucket can be counted by cause; the
  # helper's detail, which names the window, is never a field.
  test "a helper_failed computer_task exec keeps the helper's code and drops its detail" do
    row = %{
      "tool" => "computer_task",
      "success" => false,
      "duration_ms" => 40,
      "session_id" => "voice_delegation_8",
      "dispatched_by" => "engine",
      "ct_status" => "failed",
      "ct_reason" => "helper_failed",
      "ct_helper_code" => "control_surface_unavailable",
      "detail" => "Quillbox — Draft 12 has no badge"
    }

    assert {[:fermix, :tool, :exec], %{duration_ms: 40}, meta} =
             TraceFile.normalize("tool_exec", row)

    assert meta.ct_reason == "helper_failed"
    assert meta.ct_helper_code == "control_surface_unavailable"
    refute Map.has_key?(meta, :detail)
  end

  # The atom/string seam, end to end: the live emitter sends `outcome: :performed`
  # and `Trace` writes it through Jason, so the row on disk holds a string and
  # replay hands the aggregation a string where live traffic handed it an atom.
  # Both render identically downstream, but nothing proved the round trip until
  # here — so the row is built the way the daemon writes one.
  test "a tool_exec row written from an atom outcome replays as its string" do
    row =
      Jason.decode!(
        Jason.encode!(%{
          ts: "2026-09-19T12:00:00.000Z",
          type: "tool_exec",
          tool: "computer_use",
          agent: "main",
          session_id: "main-9",
          success: true,
          duration_ms: 40,
          cu_session: "cua_ab12",
          outcome: :performed
        })
      )

    assert {[:fermix, :tool, :exec], %{duration_ms: 40}, meta} =
             TraceFile.normalize("tool_exec", row)

    assert meta.cu_session == "cua_ab12"
    assert meta.outcome == "performed"
  end

  @invocation_meta %{
    session_id: "inv_inv-mfrgg2lt5vgmy3dpqzt7xk4wha",
    parent_session: "main-41",
    capability: "files",
    op: "read",
    origin: :chat,
    epoch: 3
  }

  # An invocation's whole record on the computer is these three rows, and replay
  # rebuilds each, `parent_session` included: the run is its own root, and that
  # field is the only record of which turn on the server asked.
  test "normalizes every computer_invocation agent_event row back into its event" do
    rows = [
      {"computer_invocation_start", :start, %{"duration_ms" => 0}},
      {"computer_invocation_complete", :complete,
       %{"duration_ms" => 4, "result_bytes" => 0, "status" => "refused", "refusal" => "off"}},
      {"computer_invocation_error", :error,
       %{"duration_ms" => 20_000, "result_bytes" => 0, "status" => "timed_out"}}
    ]

    for {row_event, verb, extra} <- rows do
      row =
        Map.merge(
          %{
            "ts" => "2026-11-10T09:00:00.000Z",
            "type" => "agent_event",
            "event" => row_event,
            "agent" => "files",
            "session_id" => "inv_inv-mfrgg2lt5vgmy3dpqzt7xk4wha",
            "parent_session" => "main-41",
            "capability" => "files",
            "op" => "read",
            "origin" => "chat",
            "epoch" => 3,
            "target" => "/Users/ines/Taxes/2025.pdf"
          },
          extra
        )

      assert {[:fermix, :computer_invocation, ^verb], measurements, meta} =
               TraceFile.normalize("agent_event", row)

      assert Map.take(meta, [:session_id, :parent_session, :capability, :op, :origin, :epoch]) ==
               %{
                 session_id: "inv_inv-mfrgg2lt5vgmy3dpqzt7xk4wha",
                 parent_session: "main-41",
                 capability: "files",
                 op: "read",
                 origin: "chat",
                 epoch: 3
               }

      assert meta[:status] == extra["status"]
      assert meta[:refusal] == extra["refusal"]
      refute Map.has_key?(meta, :target), "the target is in the journal, never the trace"

      if verb == :start do
        assert measurements == %{}
      else
        assert measurements == %{
                 duration_ms: extra["duration_ms"],
                 result_bytes: extra["result_bytes"]
               }
      end
    end
  end

  # The server's half of the seam: the live exec carries `invoke_status` and
  # `refusal` as atoms, `Trace` writes them through Jason, and replay reads the
  # strings back. The target and the arguments are content and still drop.
  test "a tool_exec row written from an invocation's atoms replays its four keys as strings" do
    row =
      Jason.decode!(
        Jason.encode!(%{
          ts: "2026-11-10T09:00:00.000Z",
          type: "tool_exec",
          tool: "computer_files",
          agent: "main",
          session_id: "main-41",
          success: false,
          duration_ms: 31,
          computer: "dev_7k2m9q",
          invocation: "inv-mfrgg2lt5vgmy3dpqzt7xk4wha",
          invoke_status: :refused,
          refusal: :outside_sandbox,
          target: "/Users/ines/Taxes/2025.pdf",
          args: %{path: "/Users/ines/Taxes/2025.pdf"}
        })
      )

    assert {[:fermix, :tool, :exec], %{duration_ms: 31}, meta} =
             TraceFile.normalize("tool_exec", row)

    assert meta.computer == "dev_7k2m9q"
    assert meta.invocation == "inv-mfrgg2lt5vgmy3dpqzt7xk4wha"
    assert meta.invoke_status == "refused"
    assert meta.refusal == "outside_sandbox"
    refute Map.has_key?(meta, :target)
    refute Map.has_key?(meta, :args)
  end

  # A call the home refused before sending anything (`Computers.Choice`)
  # replays why, beside its marker; the computer's name it carried does not.
  test "a tool_exec row of a call refused before sending replays its computer_refusal" do
    row =
      Jason.decode!(
        Jason.encode!(%{
          ts: "2026-11-10T09:00:00.000Z",
          type: "tool_exec",
          tool: "file_read",
          agent: "main",
          session_id: "main-41",
          success: false,
          duration_ms: 0,
          computer_refusal: "away",
          policy_enforcement: %{source: "computers", decision: "deny", phase: "pre_execution"},
          args: %{path: "/Users/ines/notes.txt", computer: "studio Mac"}
        })
      )

    assert {[:fermix, :tool, :exec], _measurements, meta} =
             TraceFile.normalize("tool_exec", row)

    assert meta.computer_refusal == "away"
    assert meta.policy_enforcement["source"] == "computers"
    refute Map.has_key?(meta, :args)
  end

  # Replay must rebuild the root live traffic builds. The rows are written the
  # way `Trace.TelemetryHandler` writes them (measurements and metadata
  # flattened, `agent` the capability, `event` the trace_event name), so the
  # atoms live traffic carries come back as strings, and the roots still match.
  @tag :tmp_dir
  test "an invocation's rows replay into the roots live traffic builds", %{tmp_dir: dir} do
    day = Path.join(dir, "2026-11-10")
    File.mkdir_p!(day)

    refused = %{@invocation_meta | session_id: "inv_inv-ab3kq7m2zx5vt4wn6pyr2cd7ha"}
    timed_out = %{@invocation_meta | session_id: "inv_inv-qz6tn2wk4mb7xv3hr5pdy2ca6e"}

    live = [
      {[:fermix, :computer_invocation, :start], %{duration_ms: 0}, refused,
       ~U[2026-11-10 09:00:00.000Z]},
      {[:fermix, :computer_invocation, :complete], %{duration_ms: 4, result_bytes: 0},
       Map.merge(refused, %{status: :refused, refusal: :off}), ~U[2026-11-10 09:00:01.000Z]},
      {[:fermix, :computer_invocation, :start], %{duration_ms: 0}, timed_out,
       ~U[2026-11-10 09:00:02.000Z]},
      {[:fermix, :computer_invocation, :error], %{duration_ms: 20_000, result_bytes: 0},
       Map.put(timed_out, :status, :timed_out), ~U[2026-11-10 09:00:22.000Z]}
    ]

    write(day, "agent_event.jsonl", Enum.map(live, &invocation_row/1))

    {_agg, from_live} = replay(live)
    {_agg, from_rows} = replay(TraceFile.read_events(dir))

    assert [%{trace: refused_root}, %{trace: failed_root}] = from_rows
    assert invocation_roots(from_rows) == invocation_roots(from_live)

    assert refused_root.metadata.status == "refused"
    assert refused_root.metadata.refusal == "off"
    refute Map.has_key?(refused_root, :error_info)
    assert failed_root.metadata.status == "timed_out"
    assert failed_root.error_info.message == "timed_out"
  end

  defp invocation_row({[:fermix, :computer_invocation, verb], measurements, metadata, at}) do
    measurements
    |> Map.merge(metadata)
    |> Map.merge(%{
      ts: DateTime.to_iso8601(at),
      type: "agent_event",
      agent: metadata.capability,
      event: "computer_invocation_#{verb}"
    })
  end

  defp invocation_roots(closed) do
    Enum.map(closed, fn %{trace: trace, spans: spans} ->
      {Map.take(trace, [:name, :tags, :metadata, :error_info, :start_time, :end_time]),
       Enum.map(spans, &Map.take(&1, [:name, :parent_span_id, :start_time, :end_time]))}
    end)
  end

  defp replay(events) do
    agg = Aggregation.new(project: "fermix", ttl_ms: 1_000_000)

    Enum.reduce(events, {agg, []}, fn {event, meas, meta, at}, {state, acc} ->
      {state, new} =
        Aggregation.apply_event(state, event, meas, meta, %{
          at: at,
          mono: DateTime.to_unix(at, :microsecond)
        })

      {state, acc ++ new}
    end)
  end

  defp write(dir, file, rows) do
    content = Enum.map_join(rows, &(Jason.encode!(&1) <> "\n"))
    File.write!(Path.join(dir, file), content)
  end
end
