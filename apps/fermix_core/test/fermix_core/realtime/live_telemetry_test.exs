defmodule FermixCore.Realtime.LiveTelemetryTest do
  use ExUnit.Case, async: false

  alias FermixCore.Realtime.LiveTelemetry

  @call_uuid "6f1c2a4e-9b3d-4c5e-8a7f-0123456789ab"

  @meta %{
    session_id: "voice_live:7",
    engine: "openai_live",
    provider: "openai",
    call_uuid: @call_uuid,
    device_id: "dev-1",
    model: "gpt-live-1",
    voice: "marin",
    provider_session_id: "sess_live_abc"
  }

  @delegation %{delegation_id: "dlg_1", revision: 2, turn_session_id: "voice_delegation_7"}
  @start_size %{instructions_bytes: 2_861, input_items: 0, input_bytes: 0}

  setup do
    handler_id = "test-voice-live-#{System.unique_integer([:positive])}"
    test_pid = self()

    events = Enum.map(LiveTelemetry.trace_event_definitions(), & &1.event)

    :telemetry.attach_many(
      handler_id,
      events,
      fn event, measurements, metadata, _config ->
        if self() == test_pid, do: send(test_pid, {:vl, event, measurements, metadata})
      end,
      nil
    )

    # `provider_error` shapes its reason through the shared content gate, so this
    # module establishes the posture it asserts against rather than reading
    # whatever an earlier module left in the global app env.
    prior = Application.get_env(:fermix_core, :telemetry, [])
    Application.put_env(:fermix_core, :telemetry, Keyword.put(prior, :capture_content, false))

    on_exit(fn ->
      :telemetry.detach(handler_id)
      Application.put_env(:fermix_core, :telemetry, prior)
    end)

    :ok
  end

  test "call_start carries the call id, the engine and the sweep floor" do
    LiveTelemetry.call_start(@meta, 900_000, @start_size)

    assert_receive {:vl, [:fermix, :voice_live, :call_start], %{}, meta}
    assert meta.agent == "voice_live"
    assert meta.session_id == "voice_live:7"
    assert meta.engine == "openai_live"
    assert meta.device_id == "dev-1"
    assert meta.model == "gpt-live-1"
    assert meta.voice == "marin"
    assert meta.max_duration_ms == 900_000
  end

  # M87: who the call runs for (`desktop`, `<kind>:<device_id>`).
  test "call_start names the endpoint the call runs for" do
    LiveTelemetry.call_start(Map.put(@meta, :endpoint, "phone:0d7f6a52"), 900_000, @start_size)

    assert_receive {:vl, [:fermix, :voice_live, :call_start], %{}, meta}
    assert meta.endpoint == "phone:0d7f6a52"
  end

  # M87: a phone's call outlives a closed session; the gap is the call's to show.
  test "a phone's detach and its resume, with the gap as the resume's duration" do
    meta = Map.put(@meta, :endpoint, "phone:0d7f6a52")
    LiveTelemetry.phone_detached(meta)

    assert_receive {:vl, [:fermix, :voice_live, :phone_detached], %{}, detached}
    assert detached.session_id == "voice_live:7"
    assert detached.endpoint == "phone:0d7f6a52"

    LiveTelemetry.phone_resumed(meta, 1_250)

    assert_receive {:vl, [:fermix, :voice_live, :phone_resumed], %{duration_ms: 1_250}, resumed}
    assert resumed.call_uuid == @call_uuid
    assert resumed.endpoint == "phone:0d7f6a52"
  end

  # M56 §4.3: what the call started with is sized, never quoted.
  test "call_start carries the size of the instructions and the starting input" do
    LiveTelemetry.call_start(@meta, 900_000, %{
      instructions_bytes: 3_174,
      input_items: 4,
      input_bytes: 612
    })

    assert_receive {:vl, [:fermix, :voice_live, :call_start], %{}, meta}
    assert meta.instructions_bytes == 3_174
    assert meta.input_items == 4
    assert meta.input_bytes == 612
  end

  test "call_start refuses a size that is not a count" do
    assert_raise FunctionClauseError, fn ->
      LiveTelemetry.call_start(@meta, 900_000, %{@start_size | input_bytes: "612"})
    end
  end

  test "session_started carries the provider session id" do
    LiveTelemetry.session_started(@meta)

    assert_receive {:vl, [:fermix, :voice_live, :session_started], %{}, meta}
    assert meta.provider_session_id == "sess_live_abc"
    assert meta.session_id == "voice_live:7"
  end

  test "delegation_start carries the delegation correlation ids" do
    LiveTelemetry.delegation_start(@meta, @delegation)

    assert_receive {:vl, [:fermix, :voice_live, :delegation_start], %{}, meta}
    assert meta.delegation_id == "dlg_1"
    assert meta.revision == 2
    assert meta.turn_session_id == "voice_delegation_7"
    assert meta.session_id == "voice_live:7"
  end

  test "delegation_stop carries the terminal status and the duration measurement" do
    LiveTelemetry.delegation_stop(@meta, @delegation, "completed", 1_234)

    assert_receive {:vl, [:fermix, :voice_live, :delegation_stop], measurements, meta}
    assert measurements == %{duration_ms: 1_234}
    assert meta.status == "completed"
    assert meta.turn_session_id == "voice_delegation_7"
    refute Map.has_key?(meta, :server_seq)
    refute Map.has_key?(meta, :shown_bytes)
  end

  # M56 §4.5: a result shown in the chat is named by its row and sized, never
  # quoted.
  test "delegation_stop names the chat row a result was shown at, and its size" do
    LiveTelemetry.delegation_stop(@meta, @delegation, "completed", 1_234, %{
      server_seq: 42,
      bytes: 913
    })

    assert_receive {:vl, [:fermix, :voice_live, :delegation_stop], _measurements, meta}
    assert meta.server_seq == 42
    assert meta.shown_bytes == 913
  end

  test "delegation_stop refuses a status outside the terminal vocabulary" do
    assert_raise FunctionClauseError, fn ->
      LiveTelemetry.delegation_stop(@meta, @delegation, "running", 10)
    end
  end

  # M56 §4.6, §7: a task that outlived its call ends after `call_stop`, and
  # its stop says so, with the same ids and the state it reached.
  test "a detached delegation's stop is flagged and may have timed out" do
    LiveTelemetry.detached_delegation_stop(@meta, @delegation, "timed_out", 1_800_000, %{
      server_seq: 51,
      bytes: 37
    })

    assert_receive {:vl, [:fermix, :voice_live, :delegation_stop], measurements, meta}
    assert measurements == %{duration_ms: 1_800_000}
    assert meta.detached == true
    assert meta.status == "timed_out"
    assert meta.session_id == "voice_live:7"
    assert meta.turn_session_id == "voice_delegation_7"
    assert meta.server_seq == 51

    LiveTelemetry.delegation_stop(@meta, @delegation, "completed", 10)
    assert_receive {:vl, [:fermix, :voice_live, :delegation_stop], _measurements, on_call}
    refute Map.has_key?(on_call, :detached)

    assert_raise FunctionClauseError, fn ->
      LiveTelemetry.delegation_stop(@meta, @delegation, "timed_out", 10)
    end

    assert_raise FunctionClauseError, fn ->
      LiveTelemetry.detached_delegation_stop(@meta, @delegation, "running", 10, nil)
    end
  end

  test "provider_error carries a bounded reason" do
    long = String.duplicate("x", 4_000)
    LiveTelemetry.provider_error(@meta, long)

    assert_receive {:vl, [:fermix, :voice_live, :provider_error], %{}, meta}
    assert String.length(meta.reason) < String.length(long)
    assert meta.session_id == "voice_live:7"
  end

  test "call_stop carries the numeric ledger and the reason that ended the call" do
    LiveTelemetry.call_stop(
      @meta,
      %{
        voice_seconds: 62,
        voice_cost_millicents: 5_167,
        backend_turns: 2,
        accounting_complete: 1
      },
      :max_session_duration
    )

    assert_receive {:vl, [:fermix, :voice_live, :call_stop], measurements, meta}

    assert measurements == %{
             voice_seconds: 62,
             voice_cost_millicents: 5_167,
             backend_turns: 2,
             accounting_complete: 1
           }

    assert meta.reason == "max_session_duration"
    assert meta.session_id == "voice_live:7"
  end

  # A measurement that is not a number reaches Opik as an unpriceable field and
  # reads as a real reading in the JSONL. Fail at the emitter instead.
  test "call_stop refuses a non-numeric measurement" do
    assert_raise ArgumentError, fn ->
      LiveTelemetry.call_stop(@meta, %{voice_seconds: :unknown}, :call_stop)
    end
  end

  # The call id is a counter that restarts with the VM; the UUID is the key of
  # the call's durable record, so it is what ties a trace to that record.
  test "every event carries the call UUID beside the call id" do
    LiveTelemetry.call_start(@meta, 900_000, @start_size)
    LiveTelemetry.delegation_stop(@meta, @delegation, "completed", 10)
    LiveTelemetry.call_stop(@meta, %{voice_seconds: 1}, :call_stop)

    for event <- [:call_start, :delegation_stop, :call_stop] do
      assert_receive {:vl, [:fermix, :voice_live, ^event], _measurements, meta}
      assert meta.call_uuid == @call_uuid
      assert meta.session_id == "voice_live:7"
    end
  end

  test "absent optional metadata is dropped, never emitted as nil" do
    LiveTelemetry.call_start(
      %{session_id: "voice_live:8", engine: "openai_live", provider: "openai"},
      60_000,
      @start_size
    )

    assert_receive {:vl, [:fermix, :voice_live, :call_start], %{}, meta}
    refute Map.has_key?(meta, :provider_session_id)
    refute Map.has_key?(meta, :call_uuid)
    refute Map.has_key?(meta, :device_id)
    refute Map.has_key?(meta, :parent_session)
    assert meta.session_id == "voice_live:8"
    assert meta.engine == "openai_live"
  end

  test "a parent session rides as correlation when the call was opened by a turn" do
    LiveTelemetry.call_start(Map.put(@meta, :parent_session, "main-3"), 60_000, @start_size)

    assert_receive {:vl, [:fermix, :voice_live, :call_start], %{}, meta}
    assert meta.parent_session == "main-3"
  end

  test "a call without a session id fails loud rather than emitting an orphan" do
    assert_raise KeyError, fn ->
      LiveTelemetry.call_start(
        %{model: "gpt-live-1", engine: "openai_live", provider: "openai"},
        60_000,
        @start_size
      )
    end
  end

  # M70 §09: the engine is the caller's to name on every event. A Grok call
  # rides the same run kind and the same events, told apart by its engine,
  # provider and pinned model, and a caller that names no engine fails loud
  # rather than being filed under GPT Live.
  test "a Grok call carries its own engine, provider and model" do
    grok = %{@meta | engine: "xai_realtime", provider: "xai", model: "grok-voice-3.0"}
    LiveTelemetry.call_start(grok, 900_000, @start_size)

    assert_receive {:vl, [:fermix, :voice_live, :call_start], %{}, meta}
    assert meta.engine == "xai_realtime"
    assert meta.provider == "xai"
    assert meta.model == "grok-voice-3.0"

    assert_raise KeyError, fn ->
      LiveTelemetry.session_started(Map.delete(@meta, :engine))
    end
  end

  test "trace_event_definitions covers every voice_live event as an agent_event" do
    definitions = LiveTelemetry.trace_event_definitions()

    assert Enum.map(definitions, & &1.event) == [
             [:fermix, :voice_live, :call_start],
             [:fermix, :voice_live, :session_started],
             [:fermix, :voice_live, :delegation_start],
             [:fermix, :voice_live, :delegation_stop],
             [:fermix, :voice_live, :provider_error],
             [:fermix, :voice_live, :call_stop],
             [:fermix, :voice_live, :phone_detached],
             [:fermix, :voice_live, :phone_resumed]
           ]

    assert Enum.all?(definitions, &(&1.trace_type == :agent_event))
    assert Enum.all?(definitions, &(&1.agent_field == :agent))

    assert Enum.map(definitions, & &1.trace_event) == [
             "voice_live_call_start",
             "voice_live_session_started",
             "voice_live_delegation_start",
             "voice_live_delegation_stop",
             "voice_live_provider_error",
             "voice_live_call_stop",
             "voice_live_phone_detached",
             "voice_live_phone_resumed"
           ]
  end
end
