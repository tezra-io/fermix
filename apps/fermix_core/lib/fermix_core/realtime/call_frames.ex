defmodule FermixCore.Realtime.CallFrames do
  @moduledoc """
  The bounds on a call's stills, enforced by the primary whatever the endpoint
  sends: a phone's camera frames (M87 Phase 2, its session's `call_frame`) and
  what the Mac shares, its camera or a screen (M117, the Realtime wire's
  `frame`). At most one a second (less the link's jitter, `jitter_ms/0`) and
  60 a minute, counted in a fixed minute from the first frame taken (the next
  frame after it starts the next minute). A frame identical to the last one
  is taken like any other: a shared screen that does not change sends the
  same bytes each time, and each says the picture held is still the current
  one, so the call's 8 s hold does not run out while the owner still shows
  it (M117). A frame dropped here is the call's to say in its log, by why,
  with the count so far (`logged?/1`); it never ends the call.

  The bounds admit the phone's documented cadence for as long as the camera is
  on: a still each second while the owner speaks, each two otherwise, and each
  six once the scene is still (the app's `CallStills`, whose cadence is
  `ScreenFeed`'s). The Mac's app sends at that cadence too. The minute's
  ceiling is not `ScreenFeed`'s 20: that bounds the frames appended to the
  Realtime model's input, each a token cost, and here the voice is blind and a
  still only waits for a hand-off, so 20 would leave an owner who speaks with
  no picture for the rest of each minute.

  The bytes are never kept here. Pure: the call holds the struct.
  """

  @minute_ms 60_000
  # The phone's fastest cadence: a still each second while the owner speaks.
  @min_interval_ms 1_000
  # One a second over the whole minute: it admits the phone at its fastest,
  # and stops the jitter allowance below adding up across a minute.
  @max_frames_per_minute 60
  # A phone paced at one frame a second reaches the primary a little early or
  # late as its link jitters; a frame that came this much sooner than a second
  # after the last is still the phone's next, not a second one in the same
  # second. The minute's ceiling bounds the rate whatever the jitter.
  @jitter_ms 100
  # A dropped frame is logged at the first of its kind and at every this many
  # after, its count named, so an endpoint that floods says so without
  # flooding the log.
  @drop_log_every 20

  @typedoc """
  Why a frame was dropped: too soon after the last one taken, the minute's
  ceiling reached, and the ones the call decides itself: a frame of a source
  that is off (a camera, a screen) and, on a phone's call, one from a session
  that is not the call's.
  """
  @type reason :: :too_soon | :minute_full | :camera_off | :screen_off | :not_attached

  @type t :: %__MODULE__{
          last_at: integer() | nil,
          minute_started: integer() | nil,
          minute_frames: non_neg_integer(),
          dropped: %{reason() => pos_integer()}
        }

  defstruct last_at: nil, minute_started: nil, minute_frames: 0, dropped: %{}

  @doc "A call that has taken no frame yet."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "How much sooner than a second after the last frame the next one may come."
  @spec jitter_ms() :: non_neg_integer()
  def jitter_ms, do: @jitter_ms

  @doc "The fastest an endpoint sends: one frame per this many milliseconds, less the jitter."
  @spec min_interval_ms() :: pos_integer()
  def min_interval_ms, do: @min_interval_ms

  @doc "The most frames taken in a minute."
  @spec max_frames_per_minute() :: pos_integer()
  def max_frames_per_minute, do: @max_frames_per_minute

  @doc """
  Takes `jpeg`, come at `now` on the call's clock, or drops it with why and
  how many have been dropped for that reason so far.
  """
  @spec admit(t(), binary(), integer()) :: {:ok, t()} | {:drop, reason(), pos_integer(), t()}
  def admit(%__MODULE__{} = frames, jpeg, now) when is_binary(jpeg) and is_integer(now) do
    cond do
      too_soon?(frames, now) -> refuse(frames, :too_soon)
      minute_full?(frames, now) -> refuse(frames, :minute_full)
      true -> {:ok, take(frames, now)}
    end
  end

  @doc "Counts a frame the call dropped for a reason of its own: the count so far, and the struct."
  @spec drop(t(), :camera_off | :screen_off | :not_attached) :: {pos_integer(), t()}
  def drop(%__MODULE__{} = frames, reason)
      when reason in [:camera_off, :screen_off, :not_attached],
      do: count(frames, reason)

  @doc """
  Whether a drop whose count so far is `count` is one the call logs: the
  first of its kind and every 20th after.
  """
  @spec logged?(pos_integer()) :: boolean()
  def logged?(count) when is_integer(count) and count > 0, do: rem(count, @drop_log_every) == 1

  defp refuse(frames, reason) do
    {dropped, frames} = count(frames, reason)
    {:drop, reason, dropped, frames}
  end

  defp count(frames, reason) do
    dropped = Map.get(frames.dropped, reason, 0) + 1
    {dropped, %{frames | dropped: Map.put(frames.dropped, reason, dropped)}}
  end

  defp too_soon?(%{last_at: nil}, _now), do: false

  defp too_soon?(frames, now),
    do: now - frames.last_at < @min_interval_ms - @jitter_ms

  defp minute_full?(frames, now),
    do: within_minute?(frames, now) and frames.minute_frames >= @max_frames_per_minute

  # The minute is the jitter allowance short: a minute whose first frame came
  # late and whose sixty-first, a second a frame later, came on time still
  # ends before that one, so a phone at one a second never meets the ceiling.
  defp within_minute?(%{minute_started: nil}, _now), do: false
  defp within_minute?(frames, now), do: now - frames.minute_started < @minute_ms - @jitter_ms

  defp take(frames, now) do
    frames =
      if within_minute?(frames, now),
        do: %{frames | minute_frames: frames.minute_frames + 1},
        else: %{frames | minute_started: now, minute_frames: 1}

    %{frames | last_at: now}
  end
end
