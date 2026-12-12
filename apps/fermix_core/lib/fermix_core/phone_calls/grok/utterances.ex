defmodule FermixCore.PhoneCalls.Grok.Utterances do
  @moduledoc """
  The called party's side of a Grok call's conversation, and the order the
  worker hears both sides in. Pure, on the call's own clock: the phone
  helper's 20 ms audio ticks (`tick/1`), counted from the answer, so every
  offset here is a measurement of the call, never a guess.

  The call's worker keeps its transcript in arrival order, so it must hear
  what the called party said before the voice's reply to it. xAI reports an
  utterance's start and end (its VAD) at once, but may finish transcribing
  it after the voice's reply has begun. So once an utterance has ended
  (`speech_stopped/2`) and while its transcription has not come
  (`transcript/2`), whatever the voice has been heard saying is held
  (`reached/2`), and released, in order, behind that transcription. The hold
  is bounded: an utterance waits `Limits.transcript_order_wait_ms/0` of
  ticks at most, and then what was held goes on, a transcription that comes
  later following it. What is held is only what was reached in that window,
  so it is bounded by the play queue's own bound.

  An utterance's offsets are its VAD start and end on the call's clock, `nil`
  for either it never saw. At most `@max_tracked` utterances are tracked at
  once, the oldest forgotten past it, its transcription then carrying no
  offsets.
  """

  alias FermixCore.PhoneCalls.Grok.Playout
  alias FermixCore.PhoneCalls.Limits

  @max_tracked 32

  @type item_id :: String.t()
  @type offsets :: %{start_ms: non_neg_integer() | nil, end_ms: non_neg_integer() | nil}

  @type t :: %__MODULE__{
          ticks: non_neg_integer(),
          open: %{item_id() => non_neg_integer()},
          awaiting: %{
            item_id() => %{
              start: non_neg_integer() | nil,
              stop: non_neg_integer(),
              left: non_neg_integer()
            }
          },
          held: [term()]
        }

  defstruct ticks: 0, open: %{}, awaiting: %{}, held: []

  @doc "A call nobody has spoken on yet."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "How far into the call the called party has heard, in milliseconds."
  @spec heard_ms(t()) :: non_neg_integer()
  def heard_ms(%__MODULE__{ticks: ticks}), do: ticks * Playout.frame_ms()

  @doc """
  One tick of the call's clock: every utterance awaiting its transcription
  waits a tick less, and what was held is released, in order, once none is
  still awaited.
  """
  @spec tick(t()) :: {[term()], t()}
  def tick(%__MODULE__{} = utterances) do
    awaiting =
      for {item_id, %{left: left} = waiting} <- utterances.awaiting,
          left > 1,
          into: %{},
          do: {item_id, %{waiting | left: left - 1}}

    release(%{utterances | ticks: utterances.ticks + 1, awaiting: awaiting})
  end

  @doc """
  Whether the utterance `item_id` has started and is still tracked: open, or
  ended and awaiting its transcription.
  """
  @spec started?(t(), item_id()) :: boolean()
  def started?(%__MODULE__{} = utterances, item_id) when is_binary(item_id),
    do: Map.has_key?(utterances.open, item_id) or Map.has_key?(utterances.awaiting, item_id)

  @doc "The called party started speaking, as xAI's `item_id`."
  @spec speech_started(t(), item_id()) :: t()
  def speech_started(%__MODULE__{} = utterances, item_id) when is_binary(item_id),
    do: %{utterances | open: bounded(Map.put(utterances.open, item_id, utterances.ticks))}

  @doc "The called party stopped: the utterance now awaits its transcription."
  @spec speech_stopped(t(), item_id()) :: t()
  def speech_stopped(%__MODULE__{} = utterances, item_id) when is_binary(item_id) do
    {start, open} = Map.pop(utterances.open, item_id)
    waiting = %{start: start, stop: utterances.ticks, left: wait_ticks()}
    %{utterances | open: open, awaiting: bounded(Map.put(utterances.awaiting, item_id, waiting))}
  end

  @doc """
  The utterance's transcription came: its offsets, and what was held behind
  it, in order, when no other is still awaited.
  """
  @spec transcript(t(), item_id()) :: {offsets(), [term()], t()}
  def transcript(%__MODULE__{} = utterances, item_id) when is_binary(item_id) do
    {offsets, utterances} = take(utterances, item_id)
    {released, utterances} = release(utterances)
    {offsets, released, utterances}
  end

  @doc """
  The voice's words the called party has now heard (`markers`, in order):
  released at once, or held behind an utterance still awaiting its
  transcription.
  """
  @spec reached(t(), [term()]) :: {[term()], t()}
  def reached(%__MODULE__{} = utterances, []), do: {[], utterances}

  def reached(%__MODULE__{awaiting: awaiting} = utterances, markers)
      when map_size(awaiting) == 0 and is_list(markers),
      do: {Enum.reverse(utterances.held, markers), %{utterances | held: []}}

  def reached(%__MODULE__{} = utterances, markers) when is_list(markers),
    do: {[], %{utterances | held: Enum.reverse(markers, utterances.held)}}

  defp take(utterances, item_id) do
    case {Map.pop(utterances.awaiting, item_id), Map.pop(utterances.open, item_id)} do
      {{%{start: start, stop: stop}, awaiting}, _open} ->
        {offsets(start, stop), %{utterances | awaiting: awaiting}}

      {{nil, _awaiting}, {start, open}} ->
        {offsets(start, nil), %{utterances | open: open}}
    end
  end

  defp release(%{awaiting: awaiting, held: held} = utterances)
       when map_size(awaiting) == 0 and held != [],
       do: {Enum.reverse(held), %{utterances | held: []}}

  defp release(utterances), do: {[], utterances}

  defp offsets(start, stop), do: %{start_ms: ms(start), end_ms: ms(stop)}

  defp ms(nil), do: nil
  defp ms(ticks), do: ticks * Playout.frame_ms()

  defp wait_ticks, do: div(Limits.transcript_order_wait_ms(), Playout.frame_ms())

  # The oldest is forgotten past the bound: ticks only grow, so the smallest
  # start or stop is the oldest.
  defp bounded(map) when map_size(map) <= @max_tracked, do: map

  defp bounded(map) do
    {oldest, _value} = Enum.min_by(map, fn {_id, value} -> age(value) end)
    Map.delete(map, oldest)
  end

  defp age(%{stop: stop}), do: stop
  defp age(start) when is_integer(start), do: start
end
