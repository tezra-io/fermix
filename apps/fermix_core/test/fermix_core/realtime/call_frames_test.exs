defmodule FermixCore.Realtime.CallFramesTest do
  @moduledoc """
  The bounds on a call's stills, a phone's camera (M87 Phase 2) or what the
  Mac shares (M117): one a second and 60 a minute, enforced by the primary
  whatever the endpoint sends, which admit the documented cadence, and a
  count of every still dropped, by why.
  """

  use ExUnit.Case, async: true

  alias FermixCore.Realtime.CallFrames
  @second CallFrames.min_interval_ms()

  test "a frame a second is taken; one sooner is dropped, give or take the link's jitter" do
    {:ok, frames} = CallFrames.admit(CallFrames.new(), "a", 0)

    assert {:drop, :too_soon, 1, frames} =
             CallFrames.admit(frames, "b", @second - CallFrames.jitter_ms() - 1)

    assert {:ok, _frames} = CallFrames.admit(frames, "b", @second - CallFrames.jitter_ms())
  end

  # A phone that sends as early as the jitter allows, every time, is held to
  # one a second over the minute.
  test "at most 60 a minute, and the next minute takes more" do
    ceiling = CallFrames.max_frames_per_minute()
    early = @second - CallFrames.jitter_ms()
    assert ceiling == 60

    frames =
      Enum.reduce(0..(ceiling - 1), CallFrames.new(), fn n, frames ->
        {:ok, frames} = CallFrames.admit(frames, "frame #{n}", n * early)
        frames
      end)

    assert {:drop, :minute_full, 1, frames} =
             CallFrames.admit(frames, "one too many", ceiling * early)

    assert {:ok, _frames} = CallFrames.admit(frames, "next minute", 60_000)
  end

  # A shared screen that does not change sends the same bytes each time, and
  # each one says the picture is still the current one (M117): dropping it
  # would let the held still age out while the owner still shows it.
  test "a frame identical to the last one taken is taken, within the same bounds" do
    {:ok, frames} = CallFrames.admit(CallFrames.new(), "same", 0)

    assert {:ok, frames} = CallFrames.admit(frames, "same", @second)
    assert {:drop, :too_soon, 1, frames} = CallFrames.admit(frames, "same", @second + 10)
    assert {:ok, frames} = CallFrames.admit(frames, "same", 2 * @second)
    assert frames.minute_frames == 3
  end

  test "a dropped frame is not counted against the ceiling" do
    {:ok, frames} = CallFrames.admit(CallFrames.new(), "a", 0)
    {:drop, :too_soon, 1, frames} = CallFrames.admit(frames, "b", 10)
    assert {:ok, _frames} = CallFrames.admit(frames, "b", @second)
  end

  # The phone's documented cadence (M87 Phase 2, the app's `CallStills`): a
  # still each second while the owner speaks, each two otherwise, and each six
  # once the scene is still. Each reaches the primary up to the link's jitter
  # late, here the worst way for the minute: the minute's first frame late, its
  # sixty-first on time.
  @cadence [{1_000, 70_000}, {2_000, 30_000}, {6_000, 36_000}, {1_000, 20_000}, {6_000, 24_000}]

  test "a phone at its documented cadence for three minutes is never dropped" do
    arrivals = arrivals(@cadence, CallFrames.jitter_ms())
    assert List.last(arrivals) >= 170_000

    {_frames, drops} =
      arrivals
      |> Enum.with_index()
      |> Enum.reduce({CallFrames.new(), []}, fn {at, n}, {frames, drops} ->
        case CallFrames.admit(frames, "still #{n}", at) do
          {:ok, frames} -> {frames, drops}
          {:drop, reason, _count, frames} -> {frames, [{n, at, reason} | drops]}
        end
      end)

    assert drops == []
  end

  test "a drop the call decides is counted by its own reason" do
    frames = CallFrames.new()

    assert {1, frames} = CallFrames.drop(frames, :camera_off)
    assert {2, frames} = CallFrames.drop(frames, :camera_off)
    assert {1, frames} = CallFrames.drop(frames, :screen_off)
    assert {1, _frames} = CallFrames.drop(frames, :not_attached)
  end

  # A drop is logged at the first of its kind and every 20th after, so an
  # endpoint that floods says so without flooding the log.
  test "a drop's count is logged at the first and every 20th" do
    assert Enum.filter(1..45, &CallFrames.logged?/1) == [1, 21, 41]
  end

  # When each still of `cadence` ({every ms, for ms}) reaches the primary: one
  # in seven `jitter` ms late, the rest on time.
  defp arrivals(cadence, jitter) do
    {sends, _end} =
      Enum.flat_map_reduce(cadence, 0, fn {every, span}, start ->
        {Enum.to_list(start..(start + span - every)//every), start + span}
      end)

    Enum.with_index(sends, fn send, n -> if rem(n, 7) == 0, do: send + jitter, else: send end)
  end
end
