defmodule FermixCore.Realtime.HandedOverCallsTest do
  @moduledoc """
  The record of the calls whose tasks were handed over to the chat (M119
  decision 8), alone: what it holds, for how long, its bound, and what it
  answers while it is not running. The test the doors to the screen ask is
  `Temporal.AccessTest`'s, the doors are `SessionManagerTest`'s and
  `Browser.AttachedTabTest`'s, and the owner that holds and lets go a call is
  `Voice.DetachedTest`'s.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Realtime.HandedOverCalls

  @call "live_call_7"

  setup do
    name = :"handed_over_calls_#{System.unique_integer([:positive])}"
    start_supervised!({HandedOverCalls, name: name})
    %{calls: name}
  end

  test "holds the call it was given, and no other", %{calls: calls} do
    refute HandedOverCalls.handed_over?(@call, calls)

    :ok = HandedOverCalls.hold(@call, calls)

    assert HandedOverCalls.handed_over?(@call, calls)
    refute HandedOverCalls.handed_over?("live_call_8", calls)
  end

  test "a hold lasts until its call is let go", %{calls: calls} do
    :ok = HandedOverCalls.hold(@call, calls)
    :ok = HandedOverCalls.hold(@call, calls)

    :ok = HandedOverCalls.release(@call, calls)

    refute HandedOverCalls.handed_over?(@call, calls)
    assert :ok = HandedOverCalls.release(@call, calls)
  end

  test "a turn that came from no call was handed over by none", %{calls: calls} do
    :ok = HandedOverCalls.hold(@call, calls)
    refute HandedOverCalls.handed_over?(nil, calls)
  end

  test "past its bound the oldest hold goes, and says so" do
    name = :"handed_over_calls_bound_#{System.unique_integer([:positive])}"
    start_supervised!({HandedOverCalls, name: name, max_holds: 2}, id: name)

    :ok = HandedOverCalls.hold("live_call_1", name)
    :ok = HandedOverCalls.hold("live_call_2", name)

    log = capture_log(fn -> :ok = HandedOverCalls.hold("live_call_3", name) end)

    assert log =~ "live_call_1 was never let go"
    refute HandedOverCalls.handed_over?("live_call_1", name)
    assert HandedOverCalls.handed_over?("live_call_2", name)
    assert HandedOverCalls.handed_over?("live_call_3", name)
  end

  # A hold nobody recorded must never pass for one: its owner refuses the
  # task instead. Letting go and reading find nothing held, which is all
  # there is while it is not running.
  test "not running, a hold fails and nothing reads as held" do
    absent = :"handed_over_calls_absent_#{System.unique_integer([:positive])}"

    assert {:error, :not_running} = HandedOverCalls.hold(@call, absent)
    refute HandedOverCalls.handed_over?(@call, absent)
    assert :ok = HandedOverCalls.release(@call, absent)
  end
end
