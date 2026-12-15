defmodule FermixCore.Memory.CompactionTelemetryTest do
  use ExUnit.Case, async: true

  alias FermixCore.Memory.CompactionTelemetry
  alias FermixCore.Memory.Compactor
  alias FermixTestSupport.TelemetryCapture

  @auto [:fermix, :compaction, :auto]
  @forced [:fermix, :compaction, :forced]
  @skipped [:fermix, :compaction, :auto_skipped]

  @key {"telegram", "40417", :root}
  @pass %{pass: 2, more?: true, before_tokens: 61_250, after_tokens: 9_830, duration_us: 1_450}
  @route %{provider: :anthropic, model: "claude-sonnet-4-6"}

  setup do
    TelemetryCapture.attach([@auto, @forced, @skipped], :emitter)
    :ok
  end

  test "all three events are agent_event rows whose agent the emitter sets" do
    assert Enum.map(CompactionTelemetry.trace_event_definitions(), &{&1.event, &1.trace_event}) ==
             [
               {@auto, "conversation_compaction"},
               {@forced, "conversation_compaction"},
               {@skipped, "conversation_compaction_skipped"}
             ]

    assert Enum.all?(
             CompactionTelemetry.trace_event_definitions(),
             &(&1.trace_type == :agent_event and &1.agent_field == :agent)
           )
  end

  test "a turn's subject is its conversation, its phase and the session it runs under" do
    assert CompactionTelemetry.subject(@key, :post_delivery, %{
             session_id: "voice_delegation_3",
             parent_session: "voice_live:9",
             context_tokens: 50_000
           }) == %{
             conversation_key: @key,
             phase: :post_delivery,
             session_id: "voice_delegation_3",
             parent_session: "voice_live:9"
           }

    assert CompactionTelemetry.subject(@key, :preflight, %{
             session_id: "main-7",
             parent_session: nil
           }) == %{conversation_key: @key, phase: :preflight, session_id: "main-7"}
  end

  test "a subject's phase is the turn's preflight or post-delivery compaction, nothing else" do
    for phase <- [:forced, :after_reply, "preflight", nil] do
      assert_raise FunctionClauseError, fn ->
        CompactionTelemetry.subject(@key, phase, %{session_id: "main-7"})
      end
    end
  end

  test "both of a turn's events carry the phase of the compaction they belong to" do
    for phase <- [:preflight, :post_delivery] do
      subject = CompactionTelemetry.subject(@key, phase, %{session_id: "main-7"})
      assert :ok = CompactionTelemetry.auto(subject, @pass, @route)
      assert :ok = CompactionTelemetry.auto_skipped(subject, :nothing_to_compact)

      assert_receive {:telemetry, @auto, _measurements, %{phase: ^phase}}
      assert_receive {:telemetry, @skipped, _measurements, %{phase: ^phase}}
    end
  end

  test "a turn's committed pass keeps its keys and adds the turn, the agent and the trigger" do
    subject = CompactionTelemetry.subject(@key, :post_delivery, %{session_id: "main-7"})
    assert :ok = CompactionTelemetry.auto(subject, @pass, @route)

    assert_receive {:telemetry, @auto, measurements, metadata}
    assert measurements == %{before_tokens: 61_250, after_tokens: 9_830, duration_us: 1_450}

    assert metadata == %{
             conversation_key: @key,
             channel: "telegram",
             chat_id: "40417",
             phase: :post_delivery,
             session_id: "main-7",
             agent: "main",
             trigger: :auto,
             provider: :anthropic,
             model: "claude-sonnet-4-6",
             pass: 2,
             max_passes: Compactor.max_passes(),
             more?: true
           }
  end

  test "a /compact pass carries its conversation, and no session or phase" do
    assert :ok = CompactionTelemetry.forced(@key, @pass)

    assert_receive {:telemetry, @forced, measurements, metadata}
    assert measurements == %{before_tokens: 61_250, after_tokens: 9_830, duration_us: 1_450}

    assert metadata == %{
             conversation_key: @key,
             channel: "telegram",
             chat_id: "40417",
             agent: "main",
             trigger: :forced,
             pass: 2,
             max_passes: Compactor.max_passes(),
             more?: true
           }

    refute Map.has_key?(metadata, :phase)
  end

  test "a skip carries its reason as the turn gave it" do
    subject = CompactionTelemetry.subject(@key, :preflight, %{session_id: "main-7"})
    assert :ok = CompactionTelemetry.auto_skipped(subject, {:http_error, 529})

    assert_receive {:telemetry, @skipped, %{count: 1}, metadata}

    assert metadata == %{
             conversation_key: @key,
             channel: "telegram",
             chat_id: "40417",
             phase: :preflight,
             session_id: "main-7",
             agent: "main",
             reason: {:http_error, 529}
           }
  end

  test "every event names the channel and chat of its conversation, whatever its thread" do
    key = {"slack", "C042", "1718.0042"}
    subject = CompactionTelemetry.subject(key, :post_delivery, %{session_id: "main-7"})

    assert :ok = CompactionTelemetry.auto(subject, @pass, @route)
    assert :ok = CompactionTelemetry.forced(key, @pass)
    assert :ok = CompactionTelemetry.auto_skipped(subject, :stale_history)

    for event <- [@auto, @forced, @skipped] do
      assert_receive {:telemetry, ^event, _measurements,
                      %{conversation_key: ^key, channel: "slack", chat_id: "C042"}}
    end
  end

  test "a pass that is not one is refused before anything is emitted" do
    subject = CompactionTelemetry.subject(@key, :post_delivery, %{session_id: "main-7"})

    assert_raise FunctionClauseError, fn ->
      CompactionTelemetry.auto(subject, %{@pass | pass: 0}, @route)
    end

    assert_raise FunctionClauseError, fn ->
      CompactionTelemetry.forced(@key, %{@pass | after_tokens: -1})
    end

    refute_received {:telemetry, _event, _measurements, _metadata}
  end
end
