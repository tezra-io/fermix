defmodule FermixCore.Bench.RecorderTest do
  use ExUnit.Case, async: true

  alias FermixCore.Bench.Recorder

  test "records duration_us and duration_ms telemetry by stage, each at its source's resolution" do
    event_us = unique_event(:us)
    event_ms = unique_event(:ms)

    {:ok, recorder} = Recorder.start(events: [{event_us, "micro"}, {event_ms, "milli"}])

    try do
      assert :ets.info(recorder.table, :write_concurrency)

      :telemetry.execute(event_us, %{duration_us: 11}, %{})
      :telemetry.execute(event_ms, %{duration_ms: 2}, %{})

      assert %{"micro" => [11], "milli" => [2_000]} = Recorder.samples(recorder)

      assert %{
               "micro" => %{count: 1, p50_us: 11, resolution_us: 1},
               "milli" => %{count: 1, p50_us: 2_000, resolution_us: 1_000}
             } = Recorder.summaries(recorder)
    after
      Recorder.stop(recorder)
    end
  end

  # The rest of the VM emits the same events (a booted engine's own agents and
  # stores, in the suite's VM): only the recorder's own process and the
  # processes it started are measured.
  test "records only events from the process that started it and the processes it started" do
    event = unique_event(:scope)
    {:ok, recorder} = Recorder.start(events: [{event, "scoped"}])

    try do
      :telemetry.execute(event, %{duration_us: 1}, %{})
      {:ok, started} = Agent.start_link(fn -> :ok end)
      :ok = Agent.get(started, fn :ok -> :telemetry.execute(event, %{duration_us: 2}, %{}) end)

      outsider = self()

      spawn(fn ->
        send(outsider, {:emitted, :telemetry.execute(event, %{duration_us: 3}, %{})})
      end)

      assert_receive {:emitted, :ok}

      assert %{"scoped" => samples} = Recorder.samples(recorder)
      assert Enum.sort(samples) == [1, 2]
    after
      Recorder.stop(recorder)
    end
  end

  test "keeps a sample it is handed and the distinct values of a stage's label key" do
    event = unique_event(:label)

    {:ok, recorder} =
      Recorder.start(events: [{event, "labelled"}], labels: %{"labelled" => :adapter})

    try do
      :telemetry.execute(event, %{duration_us: 4}, %{adapter: :b})
      :telemetry.execute(event, %{duration_us: 5}, %{adapter: :a})
      :telemetry.execute(event, %{duration_us: 6}, %{adapter: :b})
      :ok = Recorder.record(recorder, "own_clock", 250)

      assert Recorder.labels(recorder) == %{"labelled" => [:a, :b]}

      assert %{"own_clock" => %{count: 1, p50_us: 250, resolution_us: 1}} =
               Recorder.summaries(recorder)
    after
      Recorder.stop(recorder)
    end
  end

  # A stage a turn records more than once pools different operations, and its
  # median lands on whichever mode holds the middle sample: one stage per
  # operation instead, by a metadata value or by which of the turn's samples
  # it is, counted per process or per metadata value.
  test "splits a stage by a metadata value and by which of a turn's samples it is" do
    message = unique_event(:message)
    loop = unique_event(:loop)

    {:ok, recorder} =
      Recorder.start(
        events: [{message, "message"}, {loop, "loop"}],
        splits: %{
          "message" => [{:by, :direction}, {:nth, 2, {:by, :chat_id}}],
          "loop" => [{:nth, 2, :process}]
        }
      )

    try do
      # Two chats' turns interleaved, each writing two rows in order.
      for {chat, us} <- [{"a", 1}, {"b", 2}, {"a", 3}, {"a", 5}, {"b", 4}, {"a", 7}] do
        :telemetry.execute(message, %{duration_us: us}, %{direction: :outbound, chat_id: chat})
      end

      :telemetry.execute(message, %{duration_us: 9}, %{direction: :inbound, chat_id: "a"})

      # Two turns' tasks, each running its loop twice.
      parent = self()

      for _turn <- 1..2 do
        {:ok, task} =
          Task.start_link(fn ->
            :telemetry.execute(loop, %{duration_us: 20}, %{})
            :telemetry.execute(loop, %{duration_us: 30}, %{})
            send(parent, {:turn_done, self()})
          end)

        assert_receive {:turn_done, ^task}
      end

      samples = Map.new(Recorder.samples(recorder), fn {stage, us} -> {stage, Enum.sort(us)} end)

      assert samples == %{
               "message.outbound.1" => [1, 2, 5],
               "message.outbound.2" => [3, 4, 7],
               "message.inbound.1" => [9],
               "loop.1" => [20, 20],
               "loop.2" => [30, 30]
             }
    after
      Recorder.stop(recorder)
    end
  end

  defp unique_event(kind),
    do: [:fermix, :bench_test, kind, :"#{System.unique_integer([:positive])}"]
end
