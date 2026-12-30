defmodule FermixOpik.AggregatorTest do
  # async: false — the dropped trace's warning is read from the global log.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixOpik.Aggregator
  alias FermixOpik.Sender

  defmodule CaptureClient do
    @moduledoc false
    def send_trace(%{test: test, destination: destination}, closed) do
      send(test, {:exported, destination, closed})
      :ok
    end
  end

  # A sender that never reads its mailbox: one message waiting in it is a
  # backlog over a `max_queue` of 0.
  defp stalled_sender do
    stalled =
      start_supervised!(
        Supervisor.child_spec({Task, fn -> receive do: (:never_sent -> :ok) end}, id: :stalled)
      )

    send(stalled, :waiting)
    stalled
  end

  defp healthy_sender(destination) do
    start_supervised!(
      Supervisor.child_spec(
        {Sender,
         name: :"aggregator_test_#{destination}",
         client: CaptureClient,
         config: %{test: self(), destination: destination}},
        id: {:healthy, destination}
      )
    )
  end

  defp close_one_turn(aggregator) do
    Aggregator.record(
      aggregator,
      [:fermix, :agent, :message],
      %{iterations: 1},
      %{session_id: "main-aggregator-test", agent: "main", channel: :cli, chat_id: "c"},
      DateTime.utc_now()
    )

    # A synchronous call orders the assertions after the cast above.
    _state = :sys.get_state(aggregator)
  end

  test "every closed trace goes to every sender" do
    opik = healthy_sender(:opik)
    phoenix = healthy_sender(:arize_phoenix)

    aggregator =
      start_supervised!(
        {Aggregator,
         project: "fermix",
         senders: [opik: opik, arize_phoenix: phoenix],
         name: :aggregator_test_fanout,
         max_queue: 500}
      )

    close_one_turn(aggregator)

    assert_receive {:exported, :opik, %{trace: %{id: id, name: "agent:main"}}}
    assert_receive {:exported, :arize_phoenix, %{trace: %{id: ^id}}}
  end

  test "a backed-up destination drops only its own trace and names itself" do
    stalled = stalled_sender()
    opik = healthy_sender(:opik)

    aggregator =
      start_supervised!(
        {Aggregator,
         project: "fermix",
         senders: [arize_phoenix: stalled, opik: opik],
         name: :aggregator_test_backlog,
         max_queue: 0}
      )

    log = capture_log(fn -> close_one_turn(aggregator) end)

    assert log =~ "arize_phoenix sender backlog over 0; dropping a trace"
    refute log =~ "not running"
    refute log =~ "opik sender backlog"
    assert_receive {:exported, :opik, %{trace: %{name: "agent:main"}}}
    assert Process.info(stalled, :messages) == {:messages, [:waiting]}
  end

  test "a destination whose sender is not running drops its trace and says so, not backlog" do
    opik = healthy_sender(:opik)
    # Registered by no process, as while a sender restarts.
    missing = :aggregator_test_unregistered_sender

    aggregator =
      start_supervised!(
        {Aggregator,
         project: "fermix",
         senders: [arize_phoenix: missing, opik: opik],
         name: :aggregator_test_missing,
         max_queue: 500}
      )

    log = capture_log(fn -> close_one_turn(aggregator) end)

    assert log =~ "arize_phoenix sender is not running; dropping a trace"
    refute log =~ "backlog"
    assert_receive {:exported, :opik, %{trace: %{name: "agent:main"}}}
  end
end
