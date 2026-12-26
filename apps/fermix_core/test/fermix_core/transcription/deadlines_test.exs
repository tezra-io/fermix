defmodule FermixCore.Transcription.DeadlinesTest do
  # The deadlines are timers of the process that calls, so each test has its own.
  use ExUnit.Case, async: true

  alias FermixCore.Timeouts
  alias FermixCore.Transcription.Deadlines

  @arrival_ms 10_000

  # What is left of a deadline, and false once it is stopped.
  defp left(timer), do: Process.read_timer(timer)

  # A deadline that is over, its message in the mailbox.
  defp fired(message) do
    timer = Process.send_after(self(), message, 0)
    assert_receive ^message, @arrival_ms
    send(self(), message)
    timer
  end

  test "nothing runs until there is something to wait for" do
    assert Deadlines.moved(%Deadlines{}) == %Deadlines{}
    assert Deadlines.flowing(%Deadlines{}) == %Deadlines{}
  end

  test "what moves starts both over, each at its whole length" do
    before = %Deadlines{} |> Deadlines.stalled() |> Deadlines.finishing()
    # As if the line had stood still nearly long enough.
    late = %{
      before
      | stall: Process.send_after(self(), :send_stall, 60_000),
        drain: Process.send_after(self(), :drain_timeout, 60_000)
    }

    moved = Deadlines.moved(late)
    refute left(late.stall)
    refute left(late.drain)
    assert left(moved.stall) in 1..Timeouts.transcription_ws_send_stall()
    assert left(moved.drain) in 1..Timeouts.transcription_ws_close_drain()
  end

  test "however much moves, the drain ends at its total" do
    finishing = Deadlines.finishing(%Deadlines{})
    ends_in = finishing.drain_ends_at - System.monotonic_time(:millisecond)
    assert ends_in in 1..Timeouts.transcription_ws_drain_total()

    # Less than the ten seconds is left, so it is the total that runs. A clock
    # that has moved past it meanwhile gives the same message.
    soon = System.monotonic_time(:millisecond) + 50
    _shortened = Deadlines.moved(%{finishing | drain_ends_at: soon})
    assert_receive :drain_total, @arrival_ms

    # Its own message, so nothing else that runs can pass for it.
    past = System.monotonic_time(:millisecond) - 1
    _over = Deadlines.moved(%{finishing | drain_ends_at: past})
    assert_receive :drain_total, @arrival_ms
  end

  test "each message names the limit it stands for" do
    assert Deadlines.limit(:send_stall) == {:transcription_ws_send_stall, 10_000}
    assert Deadlines.limit(:drain_timeout) == {:transcription_ws_close_drain, 10_000}
    assert Deadlines.limit(:drain_total) == {:transcription_ws_drain_total, 120_000}
  end

  test "audio that goes on waiting does not start the stall over" do
    stalled = Deadlines.stalled(%Deadlines{})
    assert Deadlines.stalled(stalled) == stalled
  end

  test "a stall that is over sends nothing" do
    stalled = Deadlines.stalled(%Deadlines{})
    assert %{stall: nil} = Deadlines.flowing(stalled)
    refute left(stalled.stall)
  end

  test "a deadline overtaken on its way in is forgotten" do
    ends_at = System.monotonic_time(:millisecond) + 60_000

    for drained <- [:drain_timeout, :drain_total] do
      stall = fired(:send_stall)
      drain = fired(drained)

      moved = Deadlines.moved(%Deadlines{stall: stall, drain: drain, drain_ends_at: ends_at})
      assert left(moved.stall)
      assert left(moved.drain)
      refute_received :send_stall
      refute_received ^drained
    end
  end
end
