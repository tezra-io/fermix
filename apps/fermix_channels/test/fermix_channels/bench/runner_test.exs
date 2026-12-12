defmodule FermixChannels.Bench.RunnerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixChannels.Bench.InvalidRun
  alias FermixChannels.Bench.ReplyChannel
  alias FermixChannels.Bench.Runner
  alias FermixCore.Bench.Recorder
  alias FermixCore.Bench.Reporter
  alias FermixCore.Trace
  alias FermixCore.Trace.TelemetryHandler
  alias FermixTestSupport.NamedAgent
  alias FermixTestSupport.SafeRm

  # The clock a test hands the runner for its measured window: it moves only
  # when `TickingProvider` answers a call, by 1,000 each time.
  @clock __MODULE__.Clock

  # The bench's mock provider with one option changed for every call.
  defmodule Rescripted do
    @moduledoc false
    alias FermixCore.Bench.MockProvider

    defmacro __using__(change) do
      quote do
        @behaviour FermixCore.Providers.Adapter

        @impl true
        def chat(messages, capabilities, opts),
          do: MockProvider.chat(messages, capabilities, change(opts))

        @impl true
        def continue(state, results, opts),
          do: MockProvider.continue(state, results, change(opts))

        @impl true
        defdelegate to_provider_tools(capabilities), to: MockProvider

        @impl true
        defdelegate parse_tool_calls(response), to: MockProvider

        @impl true
        defdelegate parse_response(response), to: MockProvider

        @impl true
        defdelegate supports_streaming?(), to: MockProvider

        defp change(opts), do: Keyword.merge(opts, unquote(change))
      end
    end
  end

  # Its turn ends with other text than the scenario's.
  defmodule WrongReplyProvider do
    use Rescripted, bench_response: "not the scenario's reply"
  end

  # Its turn ends with an empty completion.
  defmodule EmptyReplyProvider do
    use Rescripted, bench_response: ""
  end

  # It answers with text at once, so the one-tool scenario's tool never runs.
  defmodule SkipsToolProvider do
    use Rescripted, bench_script: :text
  end

  defmodule TickingProvider do
    @behaviour FermixCore.Providers.Adapter
    alias FermixCore.Bench.MockProvider

    @impl true
    def chat(messages, capabilities, opts) do
      :ok = Agent.update(FermixChannels.Bench.RunnerTest.Clock, &(&1 + 1_000))
      MockProvider.chat(messages, capabilities, opts)
    end

    @impl true
    defdelegate continue(state, results, opts), to: MockProvider

    @impl true
    defdelegate to_provider_tools(capabilities), to: MockProvider

    @impl true
    defdelegate parse_tool_calls(response), to: MockProvider

    @impl true
    defdelegate parse_response(response), to: MockProvider

    @impl true
    defdelegate supports_streaming?(), to: MockProvider
  end

  # A channel that refuses every send.
  defmodule RejectingChannel do
    defdelegate build_text_reply(message), to: ReplyChannel
    defdelegate build_media_reply(message), to: ReplyChannel
    defdelegate build_turn_result(message), to: ReplyChannel
    def send_part(_part), do: {:error, :refused_by_the_test_channel}
  end

  # A channel that attaches no turn-result callback, so no outcome is reported.
  defmodule NoOutcomeChannel do
    defdelegate build_text_reply(message), to: ReplyChannel
    defdelegate build_media_reply(message), to: ReplyChannel
    defdelegate send_part(part), to: ReplyChannel
  end

  # A channel whose turn-result callback reports another outcome than the
  # queue gave it.
  defmodule MisreportingChannel do
    defdelegate build_text_reply(message), to: ReplyChannel
    defdelegate build_media_reply(message), to: ReplyChannel
    defdelegate send_part(part), to: ReplyChannel

    def build_turn_result(message) do
      report = ReplyChannel.build_turn_result(message)
      fn _outcome -> report.({:cancelled}) end
    end
  end

  test "exposes stage order in pipeline order" do
    order = Runner.stage_order()

    assert Enum.find_index(order, &(&1 == "dispatcher_normalize")) <
             Enum.find_index(order, &(&1 == "ingress_authorize"))

    assert Enum.find_index(order, &(&1 == "ingress_authorize")) <
             Enum.find_index(order, &(&1 == "agent_mailbox"))
  end

  test "does not list a CLI media scenario" do
    refute "cli_send_media" in Runner.list_scenarios()
  end

  test "runs a shared scenario and returns stage stats" do
    assert {:ok, report} =
             Runner.run(
               scenarios: ["shared_text_minimal"],
               samples: 2,
               warmup: 1,
               output: nil
             )

    scenario = report.scenarios["shared_text_minimal"]
    assert scenario.messages_dispatched == 2
    assert scenario.messages_processed == 2
    assert scenario.wall_time_us > 0
    assert scenario.throughput_messages_per_second > 0
    assert scenario.stages["dispatcher_normalize"].count == 2
    assert scenario.stages["agent_message"].count == 2
    assert scenario.stages["provider_call"].count == 2
    assert scenario.stages["receipt_to_reply"].count == 2
    assert scenario.stages["receipt_to_outcome"].count == 2
    assert report.version == Reporter.version()
  end

  # Defect: the queue delivers a reply before it commits, and the runner used
  # to send the next turn, or close its window, on the reply. A turn's commit
  # then landed in the next turn's window, the last one's in none: 2 x 200
  # rows read 399.
  test "counts every measured turn's commit in its window and none of the warmup's" do
    for name <- ["shared_text_minimal", "shared_cold_start", "shared_text_long_history"] do
      assert {:ok, report} = Runner.run(scenarios: [name], samples: 3, warmup: 2, output: nil)
      stages = report.scenarios[name].stages

      assert {name, stages["memory_message.1"].count, stages["memory_message.2"].count} ==
               {name, 3, 3}
    end
  end

  # Defect: the wall time took in the environment's start, its seeding, the
  # warmup, the teardown and the contention scenarios' 5 ms polls. The clock
  # moves by 1,000 on every provider call, by 1 on every chat row the run's
  # stores take (history seeding included), and by 1 on every link and unlink
  # a trace of the caller sees: each process an environment's start links to
  # it, and each its teardown stops. It only grows, so a window that holds a
  # start and its teardown both reads them, where a count of the caller's
  # links would read none. So a window that took in a warmup turn, seeding, a
  # start or a teardown reads other than its measured turns' 1,002 each.
  test "measures the window over the measured turns and nothing else" do
    NamedAgent.start!(@clock, fn -> 0 end)
    scope = Recorder.scope(self())
    handler = "bench-runner-test-rows-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(handler, [:fermix, :memory, :message], &__MODULE__.tick_row/4, scope)

    caller = self()
    links = trace_links!(caller)
    clock = fn -> Agent.get(@clock, & &1) + links_seen!(caller, links) end

    try do
      for {name, samples} <- [
            {"shared_text_minimal", 3},
            {"shared_text_long_history", 2},
            {"shared_fifo_contention", 4},
            {"shared_multi_conv_throughput", 3},
            {"shared_cold_start", 2},
            {"durable_text_minimal", 2},
            {"telegram_e2e_text", 2}
          ] do
        assert {:ok, report} =
                 Runner.run(
                   scenarios: [name],
                   samples: samples,
                   warmup: 2,
                   output: nil,
                   provider: TickingProvider,
                   clock: clock
                 )

        scenario = report.scenarios[name]
        assert {name, scenario.wall_time_us} == {name, samples * 1_002}

        assert scenario.throughput_messages_per_second ==
                 Float.round(samples * 1_000_000 / (samples * 1_002), 2)
      end
    after
      :telemetry.detach(handler)
      stop_tracing_links(caller, links)
    end
  end

  def tick_row(_event, _measurements, _metadata, scope) do
    if Recorder.started_by?(scope),
      do: Agent.update(@clock, &(&1 + 1))

    :ok
  end

  @link_events [:link, :unlink, :getting_linked, :getting_unlinked]

  # A `:procs` trace of the caller, sent to a process that counts its link and
  # unlink events: `link` when the caller starts a linked process,
  # `getting_unlinked` when one it is linked to stops.
  defp trace_links!(caller) do
    counter = spawn_link(fn -> count_links(0) end)
    1 = :erlang.trace(caller, true, [:procs, {:tracer, counter}])
    counter
  end

  defp stop_tracing_links(caller, counter) do
    :erlang.trace(caller, false, [:procs])
    send(counter, :stop)
  end

  # Every event the trace made before this call has reached the counter
  # (`trace_delivered`), and the counter answers in arrival order, so its count
  # holds them all.
  defp links_seen!(caller, counter) do
    ref = :erlang.trace_delivered(caller)

    receive do
      {:trace_delivered, ^caller, ^ref} -> :ok
    after
      10_000 -> flunk("the caller's trace was not delivered within 10 s")
    end

    send(counter, {:count, self(), ref})

    receive do
      {^ref, count} -> count
    after
      10_000 -> flunk("the link counter did not answer within 10 s")
    end
  end

  defp count_links(count) do
    receive do
      {:trace, _caller, event, _other} when event in @link_events ->
        count_links(count + 1)

      {:trace, _caller, _event, _detail} ->
        count_links(count)

      {:trace, _caller, _event, _other, _detail} ->
        count_links(count)

      {:count, from, ref} ->
        send(from, {ref, count})
        count_links(count)

      :stop ->
        :ok
    end
  end

  # Defect: a stage a turn records twice pooled two operations, and its median
  # fell on either one's: `memory_message` pooled the turn's user row and its
  # reply's, whose medians are 40 µs and 2 ms apart in a durable scenario.
  test "records every stage a turn repeats as one stage per operation" do
    names = ["shared_text_minimal", "shared_text_with_tools", "durable_text_with_tools"]
    assert {:ok, report} = Runner.run(scenarios: names, samples: 2, warmup: 1, output: nil)

    for name <- names do
      stages = report.scenarios[name].stages

      assert {name, stages["memory_message.1"].count, stages["memory_message.2"].count} ==
               {name, 2, 2}

      refute Map.has_key?(stages, "memory_message"), name
    end

    tools = report.scenarios["shared_text_with_tools"].stages

    for stage <- ~w(agent_iteration provider_call provider_tool_schema), n <- [1, 2] do
      assert {stage, n, tools["#{stage}.#{n}"].count} == {stage, n, 2}
    end

    assert tools["tool_exec"].count == 2
  end

  test "records a channel's messages by direction and each send of a sample by its place" do
    names = ["telegram_e2e_text", "imessage_send_media", "telegram_send_long_text_split"]
    assert {:ok, report} = Runner.run(scenarios: names, samples: 2, warmup: 1, output: nil)

    e2e = report.scenarios["telegram_e2e_text"].stages
    assert e2e["channel_message.inbound"].count == 2
    assert e2e["channel_message.outbound"].count == 2
    # Red case: the channel E2E turn recorded none of the clocks it can read.
    assert e2e["receipt_to_reply"].count == 2

    media = report.scenarios["imessage_send_media"].stages
    assert media["channel_message.outbound.1"].count == 2
    assert media["channel_message.outbound.2"].count == 2

    split = report.scenarios["telegram_send_long_text_split"].stages

    for n <- 1..10 do
      assert {n, split["channel_message.outbound.#{n}"].count} == {n, 2}
    end
  end

  test "processes all FIFO messages in the contention scenario" do
    assert {:ok, report} =
             Runner.run(
               scenarios: ["shared_fifo_contention"],
               samples: 5,
               warmup: 0,
               output: nil
             )

    scenario = report.scenarios["shared_fifo_contention"]
    assert scenario.messages_dispatched == 5
    assert scenario.messages_processed == scenario.messages_dispatched
    assert scenario.stages["dispatcher_normalize"].count == 5
    assert scenario.stages["agent_message"].count == scenario.messages_processed
  end

  test "reports throughput for the multi-conversation scenario" do
    assert {:ok, report} =
             Runner.run(
               scenarios: ["shared_multi_conv_throughput"],
               samples: 101,
               warmup: 0,
               output: nil
             )

    scenario = report.scenarios["shared_multi_conv_throughput"]
    assert scenario.messages_dispatched == 101
    assert scenario.messages_processed == 101
    assert scenario.wall_time_us > 0
    assert scenario.throughput_messages_per_second > 0
    assert scenario.stages["agent_message"].count == 101
  end

  test "reports long-history setup work separately from measured samples" do
    assert {:ok, report} =
             Runner.run(
               scenarios: ["shared_text_long_history"],
               samples: 1,
               warmup: 1,
               output: nil
             )

    scenario = report.scenarios["shared_text_long_history"]
    assert scenario.setup.history_conversations_seeded == 2
    assert scenario.setup.history_messages_seeded == 200
    assert scenario.messages_processed == 1
    assert scenario.stages["history_fetch"].count == 1
  end

  test "runs cold-start samples with a fresh agent per sample" do
    assert {:ok, report} =
             Runner.run(
               scenarios: ["shared_cold_start"],
               samples: 2,
               warmup: 0,
               output: nil
             )

    scenario = report.scenarios["shared_cold_start"]
    assert scenario.messages_dispatched == 2
    assert scenario.messages_processed == 2
    assert scenario.setup.environments_started == 2
  end

  test "runs a durable turn until both of its chat rows are in its database" do
    for name <- ["durable_text_minimal", "durable_text_with_tools"] do
      assert {:ok, report} = Runner.run(scenarios: [name], samples: 2, warmup: 1, output: nil)
      scenario = report.scenarios[name]

      for stage <- ["receipt_to_reply", "receipt_to_outcome", "receipt_to_rows"] do
        assert {name, stage, scenario.stages[stage].count} == {name, stage, 2}
      end

      assert scenario.stages["memory_message.2"].count == 2
    end
  end

  # Counts the calls a traced process makes, as their tracer.
  defmodule CallCounter do
    use GenServer

    def start_link(_arg), do: GenServer.start_link(__MODULE__, :ok)

    @impl true
    def init(:ok), do: {:ok, 0}

    @impl true
    def handle_info({:trace, _pid, :call, _mfa}, count), do: {:noreply, count + 1}

    @impl true
    def handle_call(:count, _from, count), do: {:reply, count, count}
  end

  # Defect: the harness read a durable turn's rows back inside the measured
  # window, its own check counted as the engine's time. The clock moves by
  # 1,000 on every read the run makes from the caller's process.
  test "reads a durable turn's rows back after its window closes" do
    counter = start_supervised!(CallCounter)
    read = {FermixCore.Memory.Repo, :get_messages, 2}
    test = self()

    clock = fn ->
      # Every call traced so far has reached the counter.
      ref = :erlang.trace_delivered(test)

      receive do
        {:trace_delivered, ^test, ^ref} -> GenServer.call(counter, :count) * 1_000
      after
        10_000 -> flunk("the call trace was not delivered within 10 s")
      end
    end

    1 = :erlang.trace(test, true, [:call, {:tracer, counter}])
    1 = :erlang.trace_pattern(read, true, [])

    try do
      assert {:ok, report} =
               Runner.run(
                 scenarios: ["durable_text_minimal"],
                 samples: 2,
                 warmup: 1,
                 output: nil,
                 clock: clock
               )

      assert report.scenarios["durable_text_minimal"].wall_time_us == 0
      # Reach: every turn, the warmup's included, was read back.
      assert clock.() == 3_000
    after
      :erlang.trace(test, false, [:call])
      :erlang.trace_pattern(read, false, [])
    end
  end

  # Red case: the rows were read back under the agent id "main" whatever id
  # the run's agent wrote them under.
  test "reads a durable turn's rows back under the agent id the run gives its agent" do
    memory = Application.get_env(:fermix_core, :memory, [])
    agent_id = "bench-runner-test-agent"
    Application.put_env(:fermix_core, :memory, Keyword.put(memory, :agent_id, agent_id))

    try do
      assert {:ok, report} =
               Runner.run(scenarios: ["durable_text_minimal"], samples: 1, warmup: 0, output: nil)

      assert report.scenarios["durable_text_minimal"].messages_processed == 1
    after
      Application.put_env(:fermix_core, :memory, memory)
    end
  end

  # Hermetic: the run's scratch files go into the directory a test hands it,
  # never a wildcard over the shared temporary directory. A directory that does
  # not exist proves the run makes them there.
  test "makes its scratch files in the directory it is given and removes every one" do
    dir = SafeRm.make_tmp_dir!("bench-runner-scratch")
    scratch = scratch_dir!(dir)
    missing = Path.join(dir, "missing")

    try do
      for name <- ["durable_text_minimal", "telegram_send_media"] do
        assert_raise File.Error, fn ->
          Runner.run(scenarios: [name], samples: 1, warmup: 0, output: nil, tmp_dir: missing)
        end

        assert {:ok, _report} =
                 Runner.run(
                   scenarios: [name],
                   samples: 1,
                   warmup: 0,
                   output: nil,
                   tmp_dir: scratch
                 )

        assert {name, File.ls!(scratch)} == {name, []}
      end
    after
      SafeRm.rm_rf!(dir)
    end
  end

  # Red case: a process whose start fails exits its caller through the link
  # before any rescue runs, so the database directory, its telemetry handler
  # and the channels' configuration outlived the run.
  test "a start that fails stops what it started and raises its own failure" do
    dir = SafeRm.make_tmp_dir!("bench-runner-start")
    scratch = scratch_dir!(dir)
    telegram = Application.get_env(:fermix_channels, :telegram)

    try do
      for name <- ["durable_text_minimal", "telegram_e2e_text"] do
        capture_log(fn ->
          assert_raise RuntimeError, ~r/could not start its agent/, fn ->
            Runner.run(
              scenarios: [name],
              samples: 1,
              warmup: 0,
              output: nil,
              tmp_dir: scratch,
              provider: "not a provider module"
            )
          end
        end)

        assert {name, File.ls!(scratch)} == {name, []}
        assert {name, durable_handlers()} == {name, []}
        assert {name, Application.get_env(:fermix_channels, :telegram)} == {name, telegram}
      end
    after
      SafeRm.rm_rf!(dir)
    end
  end

  # A cleanup that cannot remove the database must say so and let the failure
  # that ended the run through.
  test "a cleanup that cannot remove its database never replaces the run's own failure" do
    dir = SafeRm.make_tmp_dir!("bench-runner-vanish")
    scratch = scratch_dir!(dir)
    NamedAgent.start!(@clock, fn -> 0 end)

    # The window opens before the first measured turn: the database's
    # directory goes then, from under the open database.
    clock = fn ->
      for entry <- File.ls!(scratch) do
        SafeRm.rm_rf!(Path.join(scratch, entry))
        Agent.update(@clock, &(&1 + 1))
      end

      0
    end

    try do
      log =
        capture_log(fn ->
          error =
            assert_raise InvalidRun, fn ->
              Runner.run(
                scenarios: ["durable_text_minimal"],
                samples: 1,
                warmup: 0,
                output: nil,
                tmp_dir: scratch,
                clock: clock,
                provider: WrongReplyProvider
              )
            end

          assert error.reason == :wrong_reply
        end)

      assert Agent.get(@clock, & &1) == 1
      assert log =~ "benchmark database not removed"
    after
      SafeRm.rm_rf!(dir)
    end
  end

  # A directory of the test's own for the run's scratch files: the one
  # `SafeRm` makes holds its marker.
  defp scratch_dir!(dir) do
    scratch = Path.join(dir, "scratch")
    File.mkdir!(scratch)
    scratch
  end

  defp durable_handlers do
    [:fermix, :memory, :message]
    |> :telemetry.list_handlers()
    |> Enum.filter(&durable_handler?(&1.id))
  end

  # Other tests attach their handlers under ids of any term, a reference among
  # them; the run's own is a string.
  defp durable_handler?(id) when is_binary(id),
    do: String.starts_with?(id, "fermix-bench-durable-")

  defp durable_handler?(_id), do: false

  test "runs adapter scenarios and reports adapter stages" do
    assert {:ok, report} =
             Runner.run(
               scenarios: ["telegram_send_short_text"],
               samples: 1,
               warmup: 0,
               output: nil
             )

    scenario = report.scenarios["telegram_send_short_text"]
    assert scenario.messages_dispatched == 1
    assert scenario.messages_processed == 1
    assert scenario.stages["channel_render"].count == 1
    assert scenario.stages["channel_message.outbound"].count == 1
  end

  test "runs channel E2E smoke scenarios through dispatcher and adapter reply" do
    assert {:ok, report} =
             Runner.run(
               scenarios: ["telegram_e2e_text"],
               samples: 1,
               warmup: 0,
               output: nil
             )

    scenario = report.scenarios["telegram_e2e_text"]
    assert scenario.messages_dispatched == 1
    assert scenario.messages_processed == 1
    assert scenario.stages["dispatcher_normalize"].count == 1
    assert scenario.stages["agent_message"].count == 1
    assert scenario.stages["channel_message.inbound"].count == 1
    assert scenario.stages["channel_message.outbound"].count == 1
    assert scenario.stages["memory_message.2"].count == 1
  end

  # MILESTONE_54 §17: the iMessage adapter against the bench's fake helper.
  test "runs every iMessage adapter scenario through the fake helper" do
    scenarios = [
      "imessage_parse_inbound",
      "imessage_send_short_text",
      "imessage_send_long_text_split",
      "imessage_send_media",
      "imessage_e2e_text"
    ]

    assert Enum.all?(scenarios, &(&1 in Runner.list_scenarios()))

    assert {:ok, report} = Runner.run(scenarios: scenarios, samples: 1, warmup: 0, output: nil)

    for name <- scenarios do
      assert report.scenarios[name].messages_processed == 1, name
    end

    assert report.scenarios["imessage_send_long_text_split"].stages["channel_message.outbound.5"].count ==
             1

    assert report.scenarios["imessage_e2e_text"].stages["agent_message"].count == 1
  end

  test "runs webhook idempotency smoke scenario" do
    assert {:ok, report} =
             Runner.run(
               scenarios: ["webhook_ingress_idempotency"],
               samples: 2,
               warmup: 0,
               output: nil
             )

    scenario = report.scenarios["webhook_ingress_idempotency"]
    assert scenario.messages_dispatched == 2
    assert scenario.messages_processed == 2
    assert scenario.stages["idempotency_check"].count == 2
  end

  # Defect: the configuration read "mock" and "no trace writes" as literals,
  # while the suite's VM attaches the trace writer to the events it records.
  test "reports the provider and the trace writer it observed" do
    dir = FermixTestSupport.SafeRm.make_tmp_dir!("bench-runner-trace")
    server = :"bench_runner_trace_#{System.unique_integer([:positive])}"
    start_supervised!({Trace, base_dir: dir, name: server, timer_enabled: false})
    prefix = "bench-runner-test-#{System.unique_integer([:positive])}"
    :ok = TelemetryHandler.attach(trace_server: server, handler_prefix: prefix)

    try do
      assert {:ok, report} =
               Runner.run(scenarios: ["shared_text_minimal"], samples: 1, warmup: 0, output: nil)

      assert %{provider_mode: "mock", provider_adapters: ["bench_mock"]} = report.config
      assert report.config.trace_writes_enabled
      assert "#{prefix}-fermix-provider-call" in report.config.telemetry_handlers
      assert report.scenarios["shared_text_minimal"].provider_adapters == ["bench_mock"]
    after
      TelemetryHandler.detach(prefix)
      # Every record cast before the detach is written before the directory goes.
      _state = :sys.get_state(server)
      FermixTestSupport.SafeRm.rm_rf!(dir)
    end
  end

  # Red case: the queue reports a turn whose send the channel refused as
  # completed (`Queue.deliver_response/3`); the run must not.
  test "a send the channel refuses makes the run invalid" do
    error =
      assert_raise InvalidRun, fn ->
        capture_log(fn ->
          Runner.run(
            scenarios: ["shared_text_minimal"],
            samples: 2,
            warmup: 0,
            output: nil,
            channel: RejectingChannel
          )
        end)
      end

    assert %{scenario: "shared_text_minimal", reason: :send_rejected} = error
    assert error.detail =~ ":refused_by_the_test_channel"
  end

  # Red case: a wrong reply.
  test "a turn that replies with anything but its scenario's reply makes the run invalid" do
    error =
      assert_raise InvalidRun, fn ->
        Runner.run(
          scenarios: ["shared_text_minimal"],
          samples: 2,
          warmup: 0,
          output: nil,
          provider: WrongReplyProvider
        )
      end

    assert %{scenario: "shared_text_minimal", reason: :wrong_reply} = error
    assert error.detail =~ ~s({:text, "not the scenario's reply"})
    assert error.detail =~ ~s({:text, "bench final"})
  end

  # Red case: an empty completion reaches the channel as the queue's retry
  # text, and the queue still reports the turn completed.
  test "a turn whose provider returns an empty completion makes the run invalid" do
    error =
      assert_raise InvalidRun, fn ->
        Runner.run(
          scenarios: ["shared_text_minimal"],
          samples: 1,
          warmup: 0,
          output: nil,
          provider: EmptyReplyProvider
        )
      end

    assert %{reason: :wrong_reply} = error
    assert error.detail =~ "I didn't get a response"
  end

  test "parallel turns that reply with anything but their scenario's reply make the run invalid" do
    error =
      assert_raise InvalidRun, fn ->
        Runner.run(
          scenarios: ["shared_multi_conv_throughput"],
          samples: 3,
          warmup: 0,
          output: nil,
          provider: WrongReplyProvider
        )
      end

    assert %{scenario: "shared_multi_conv_throughput", reason: :wrong_reply} = error
  end

  test "a channel E2E turn that replies with anything but its scenario's reply makes the run invalid" do
    error =
      assert_raise InvalidRun, fn ->
        Runner.run(
          scenarios: ["telegram_e2e_text"],
          samples: 1,
          warmup: 0,
          output: nil,
          provider: WrongReplyProvider
        )
      end

    assert %{scenario: "telegram_e2e_text", reason: :wrong_reply} = error
    assert error.detail =~ "not the scenario's reply"
  end

  # Red case: a turn that never reports its terminal outcome.
  test "a turn that ends without a terminal outcome makes the run invalid" do
    error =
      assert_raise InvalidRun, fn ->
        Runner.run(
          scenarios: ["shared_text_minimal"],
          samples: 1,
          warmup: 0,
          output: nil,
          channel: NoOutcomeChannel
        )
      end

    assert %{scenario: "shared_text_minimal", reason: :no_terminal_outcome} = error
  end

  test "a turn that reports another terminal outcome than its scenario's makes the run invalid" do
    error =
      assert_raise InvalidRun, fn ->
        Runner.run(
          scenarios: ["shared_text_minimal"],
          samples: 1,
          warmup: 0,
          output: nil,
          channel: MisreportingChannel
        )
      end

    assert %{reason: :wrong_outcome} = error
    assert error.detail =~ "{:cancelled}"
  end

  # Red case: the one-tool scenario whose tool never ran replies and completes
  # like any text turn; only its stages tell.
  test "the one-tool scenario with its tool skipped makes the run invalid by its shape" do
    error =
      assert_raise InvalidRun, fn ->
        Runner.run(
          scenarios: ["shared_text_with_tools"],
          samples: 2,
          warmup: 0,
          output: nil,
          provider: SkipsToolProvider
        )
      end

    assert %{scenario: "shared_text_with_tools", reason: :shape} = error
    assert error.detail =~ "shared_text_with_tools/tool_exec: missing; its turns record 2 samples"

    assert error.detail =~
             "shared_text_with_tools/provider_call.2: missing; its turns record 2 samples"
  end

  test "accepts the iteration-cap reply and failure as the max-iteration scenario's own" do
    assert {:ok, report} =
             Runner.run(
               scenarios: ["shared_text_max_iter"],
               samples: 1,
               warmup: 0,
               output: nil
             )

    assert report.scenarios["shared_text_max_iter"].messages_processed == 1
  end

  # A sample's identity (a webhook event id, the media a send claims) must not
  # repeat across the warmup, the measured samples or a second pass in the same
  # VM, as `--runs` makes: a repeat is refused, or skipped as already sent.
  test "gives every webhook sample its own event id across the warmup and every pass" do
    for _pass <- 1..2 do
      assert {:ok, report} =
               Runner.run(
                 scenarios: ["webhook_ingress_idempotency"],
                 samples: 2,
                 warmup: 2,
                 output: nil
               )

      assert stage_count(report, "webhook_ingress_idempotency", "idempotency_check") == 2
    end
  end

  test "sends every media sample across the warmup and every pass" do
    for _pass <- 1..2 do
      assert {:ok, report} =
               Runner.run(scenarios: ["telegram_send_media"], samples: 2, warmup: 2, output: nil)

      assert stage_count(report, "telegram_send_media", "channel_message.outbound") == 2
    end
  end

  test "rejects unknown scenarios" do
    assert {:error, {:unknown_scenarios, ["missing"]}} =
             Runner.run(scenarios: ["missing"], samples: 1, warmup: 0, output: nil)
  end

  # The wait for a turn's reply bounds a turn that hangs; it measures nothing.
  # At 2 s it failed the first turn of a cold VM on a runner whose cores were
  # all busy (M107), so it stays at or above the suite's own floor for a named
  # wait (AGENTS.md, Tests under load).
  test "waits at least ten seconds for a turn's reply before it fails the run" do
    assert Runner.reply_timeout_ms() >= 10_000
  end

  defp stage_count(report, scenario, stage) do
    case report.scenarios[scenario].stages[stage] do
      nil -> 0
      stats -> stats.count
    end
  end
end
