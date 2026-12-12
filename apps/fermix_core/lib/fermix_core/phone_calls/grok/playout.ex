defmodule FermixCore.PhoneCalls.Grok.Playout do
  @moduledoc """
  A Grok phone call's play queue: what the voice said, waiting to be played
  to the called party one 20 ms frame at a time. The voice produces speech
  faster than a phone plays it; the queue paces it, and it is what knows
  exactly how much of each reply the listener has heard. Pure and bounded:
  no clock, no process.

  What arrives goes in at the tail, in arrival order:

    * audio for one part of an item (`audio/3`: its response, `item_id` and
      `content_index`, base64 of any length), decoded here and cut into
      160-byte frames of G.711 mu-law. A remainder shorter than a frame
      is kept until more of the same part arrives or its response is done
      (`response_done/2`), then padded with mu-law silence (`0xFF`); audio
      of another part means the one before it is complete, and its
      remainder is padded then.
    * a marker (`marker/2`): a transcript fragment the voice said, to be
      reported once the listener has heard everything before it, or the
      voice's finish, to be reported once everything before it has been
      played. A marker that arrives while a remainder is waiting waits
      behind the frame that remainder becomes, so it is never reported
      before the audio that came before it.

  `tick/1` is called once for each 20 ms frame the phone helper hands over,
  the call's clock: it reports every marker reached and releases at most one
  frame to play. A marker after a frame is reached at the tick after that
  frame was released, once it has been played.

  `clear/1` is a barge-in: every frame and marker not yet played is dropped,
  and it answers, for each item cut short, how much of it was released (20
  ms a frame), where the listener stopped hearing it, and every marker it
  dropped, in the order they were queued: what was dropped is this module's
  to say, so a finish among them (the called party spoke over the goodbye,
  and the conversation is not over) is known without a second account of
  the queue. An item is cut short while some of it is still to play, or
  while it is the part still receiving audio; one played to its end is
  forgotten and is no target.

  The queue holds at most `Limits.max_play_queue_frames/0` frames, a waiting
  remainder counted as one, and as many markers; anything that would pass
  either answers `{:error, :overrun}` and changes nothing. Audio and markers
  of a response the bridge has fenced are the bridge's to refuse, not this
  module's.
  """

  alias FermixCore.PhoneCalls.Limits

  @frame_bytes 160
  @frame_ms 20
  @silence 0xFF

  @typedoc "One part of an item, as xAI names it in an audio delta."
  @type part :: %{response_id: String.t(), item_id: String.t(), content_index: non_neg_integer()}

  @typedoc "Where the listener stopped hearing an item cut short."
  @type target :: %{
          item_id: String.t(),
          content_index: non_neg_integer(),
          audio_end_ms: non_neg_integer()
        }

  @typedoc "Anything to be reported once the listener has heard what came before it."
  @type marker :: term()

  @type key :: {String.t(), non_neg_integer()}

  @type t :: %__MODULE__{
          queue: :queue.queue({:frame, key(), binary()} | {:marker, marker()}),
          frames: non_neg_integer(),
          markers: non_neg_integer(),
          open: nil | %{key: key(), response_id: String.t(), rest: binary()},
          held: [marker()],
          items: %{key() => %{released: non_neg_integer(), queued: non_neg_integer()}}
        }

  defstruct queue: :queue.new(), frames: 0, markers: 0, open: nil, held: [], items: %{}

  @doc "An empty queue."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "The bytes of one frame: 20 ms of G.711 at 8 kHz."
  @spec frame_bytes() :: pos_integer()
  def frame_bytes, do: @frame_bytes

  @doc "How long one frame plays, the call's tick."
  @spec frame_ms() :: pos_integer()
  def frame_ms, do: @frame_ms

  @doc """
  Audio for `part`, base64 of any length, at the tail. `{:error,
  :invalid_audio}` for text that is no base64 and `{:error, :overrun}` past
  the bound, either changing nothing.
  """
  @spec audio(t(), part(), String.t()) :: {:ok, t()} | {:error, :invalid_audio | :overrun}
  def audio(%__MODULE__{} = playout, %{item_id: item_id, content_index: index} = part, base64)
      when is_binary(item_id) and is_integer(index) and index >= 0 and
             is_binary(part.response_id) and is_binary(base64) do
    with {:ok, bytes} <- decode(base64) do
      playout
      |> switch_to({item_id, index}, part.response_id)
      |> append(bytes)
      |> within_bound()
    end
  end

  @doc """
  `marker` at the tail, behind a remainder still waiting if there is one.
  `{:error, :overrun}` past the bound, changing nothing.
  """
  @spec marker(t(), marker()) :: {:ok, t()} | {:error, :overrun}
  def marker(%__MODULE__{} = playout, marker) do
    cond do
      playout.markers >= Limits.max_play_queue_frames() -> {:error, :overrun}
      rest(playout) == "" -> {:ok, enqueue_markers(counted(playout), [marker])}
      true -> {:ok, %{counted(playout) | held: [marker | playout.held]}}
    end
  end

  @doc "The response `response_id` is done: a remainder of it waiting is padded and queued."
  @spec response_done(t(), String.t()) :: t()
  def response_done(%__MODULE__{open: %{response_id: response_id}} = playout, response_id)
      when is_binary(response_id),
      do: close_open(playout)

  def response_done(%__MODULE__{} = playout, response_id) when is_binary(response_id),
    do: playout

  @doc """
  One tick: every marker reached, at most one frame to play (base64, the
  phone helper's form, `nil` when none is ready) and the queue after it.
  """
  @spec tick(t()) :: {[marker()], String.t() | nil, t()}
  def tick(%__MODULE__{} = playout) do
    {reached, playout} = reached(playout, [])

    case :queue.out(playout.queue) do
      {{:value, {:frame, key, bytes}}, queue} ->
        {reached, Base.encode64(bytes), release(%{playout | queue: queue}, key)}

      {:empty, _queue} ->
        {reached, nil, playout}
    end
  end

  @doc """
  A barge-in: every frame and marker not yet played is dropped. Answers each
  item cut short as a target, with the milliseconds of it released, and the
  markers dropped, in the order they were queued (those waiting behind a
  remainder last).
  """
  @spec clear(t()) :: {[target()], [marker()], t()}
  def clear(%__MODULE__{items: items} = playout) do
    targets =
      for {{item_id, index}, %{released: released}} <- items,
          do: %{item_id: item_id, content_index: index, audio_end_ms: released * @frame_ms}

    queued = for {:marker, marker} <- :queue.to_list(playout.queue), do: marker
    {targets, queued ++ Enum.reverse(playout.held), new()}
  end

  @doc "Whether nothing is left to play or to report."
  @spec drained?(t()) :: boolean()
  def drained?(%__MODULE__{} = playout),
    do: :queue.is_empty(playout.queue) and playout.held == [] and rest(playout) == ""

  defp decode(base64) do
    case Base.decode64(base64) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, :invalid_audio}
    end
  end

  # Audio of another part completes the one still open: its remainder is
  # padded first.
  defp switch_to(%{open: %{key: key}} = playout, key, _response_id), do: playout

  defp switch_to(playout, key, response_id) do
    playout = close_open(playout)

    %{
      playout
      | open: %{key: key, response_id: response_id, rest: ""},
        items: track(playout.items, key)
    }
  end

  defp append(%{open: open} = playout, bytes) do
    {frames, rest} = frames(open.rest <> bytes)
    queued = queue_frames(playout, open.key, frames)
    %{queued | open: %{open | rest: rest}}
  end

  # The first new frame completes the remainder the held markers wait behind.
  defp queue_frames(playout, _key, []), do: playout

  defp queue_frames(playout, key, [first | others]) do
    playout
    |> enqueue_frame(key, first)
    |> release_held()
    |> then(&Enum.reduce(others, &1, fn frame, acc -> enqueue_frame(acc, key, frame) end))
  end

  defp close_open(%{open: nil} = playout), do: playout

  defp close_open(%{open: %{key: key, rest: rest}} = playout) do
    playout = if rest == "", do: playout, else: enqueue_frame(playout, key, pad(rest))
    forget_played(%{release_held(playout) | open: nil}, key)
  end

  defp enqueue_frame(playout, key, bytes) do
    items = Map.update!(playout.items, key, &%{&1 | queued: &1.queued + 1})
    queue = :queue.in({:frame, key, bytes}, playout.queue)
    %{playout | queue: queue, frames: playout.frames + 1, items: items}
  end

  # Held newest first; queued in arrival order.
  defp release_held(%{held: held} = playout),
    do: %{enqueue_markers(playout, Enum.reverse(held)) | held: []}

  defp enqueue_markers(playout, markers),
    do: %{playout | queue: Enum.reduce(markers, playout.queue, &:queue.in({:marker, &1}, &2))}

  defp counted(playout), do: %{playout | markers: playout.markers + 1}

  defp within_bound(playout) do
    waiting = if rest(playout) == "", do: 0, else: 1

    if playout.frames + waiting <= Limits.max_play_queue_frames(),
      do: {:ok, playout},
      else: {:error, :overrun}
  end

  defp reached(playout, acc) do
    case :queue.peek(playout.queue) do
      {:value, {:marker, marker}} ->
        reached(
          %{playout | queue: :queue.drop(playout.queue), markers: playout.markers - 1},
          [marker | acc]
        )

      _frame_or_empty ->
        {Enum.reverse(acc), playout}
    end
  end

  defp release(playout, key) do
    items =
      Map.update!(playout.items, key, &%{&1 | queued: &1.queued - 1, released: &1.released + 1})

    forget_played(%{playout | frames: playout.frames - 1, items: items}, key)
  end

  # An item played to its end (nothing of it left to play, and no longer
  # the part receiving audio) is forgotten: it can no longer be cut short.
  defp forget_played(%{open: %{key: key}} = playout, key), do: playout

  defp forget_played(playout, key) do
    case Map.fetch(playout.items, key) do
      {:ok, %{queued: 0}} -> %{playout | items: Map.delete(playout.items, key)}
      _still_queued -> playout
    end
  end

  defp track(items, key), do: Map.put_new(items, key, %{released: 0, queued: 0})

  defp frames(bytes) do
    whole = div(byte_size(bytes), @frame_bytes) * @frame_bytes
    <<complete::binary-size(whole), rest::binary>> = bytes
    {for(<<frame::binary-size(@frame_bytes) <- complete>>, do: frame), rest}
  end

  defp pad(rest), do: rest <> :binary.copy(<<@silence>>, @frame_bytes - byte_size(rest))

  defp rest(%{open: nil}), do: ""
  defp rest(%{open: %{rest: rest}}), do: rest
end
