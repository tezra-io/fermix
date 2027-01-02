defmodule FermixCore.Coding.Executor.Replies do
  @moduledoc """
  What a Fermix turn has said since it read each message another session sent
  it, which is the answer that goes back as the turn ends.

  A steer its agent had not read when a native turn ended runs as a further
  native turn of the same Fermix turn, so one turn can answer several readers
  with several final replies. The answer to a message is the last reply of
  every native turn since it was read, in order: an earlier one was written
  before the agent had the message. A turn toward a goal goes on over as many
  native turns as that takes, so of many replies the first and the last few are
  the answer, and no other is kept.
  """
  defstruct said: 0, finals: [], reads: %{}

  # A native turn's last reply: that turn, which of them it is, how many replies the whole turn
  # had given with it, and its text.
  @typep final :: {String.t() | nil, pos_integer(), pos_integer(), String.t()}
  @opaque t :: %__MODULE__{
            said: non_neg_integer(),
            finals: [final()],
            reads: %{String.t() => non_neg_integer()}
          }

  @last 7
  @left_out "[Replies between the first and the last few were left out.]"

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Native turn `turn` gave the whole reply `text`, its last one so far. It is kept once a message
  was read, as it answers none before.
  """
  @spec said(t(), String.t() | nil, String.t()) :: t()
  def said(%__MODULE__{said: n, reads: reads} = replies, turn, text)
      when reads == %{} and (is_binary(turn) or is_nil(turn)) and is_binary(text),
      do: %{replies | said: n + 1}

  def said(%__MODULE__{said: n} = replies, turn, text)
      when (is_binary(turn) or is_nil(turn)) and is_binary(text) do
    {nth, earlier} = place(replies.finals, turn)
    finals = [{turn, nth, n + 1, text} | earlier]
    %{replies | said: n + 1, finals: kept(finals, Map.values(replies.reads))}
  end

  defp place([{turn, nth, _n, _text} | earlier], turn), do: {nth, earlier}
  defp place([{_turn, nth, _n, _text} | _] = finals, _new), do: {nth + 1, finals}
  defp place([], _turn), do: {1, []}

  # The last few, and the first one since each message was read: no answer has another.
  defp kept(finals, reads) do
    {last, before} = Enum.split(finals, @last)
    firsts = for at <- reads, first = first(finals, at), uniq: true, do: first
    last ++ Enum.filter(before, &(&1 in firsts))
  end

  defp first(finals, at),
    do: finals |> Enum.take_while(fn {_turn, _nth, n, _text} -> n > at end) |> List.last()

  @doc "The agent has message `id` from here on."
  @spec read(t(), String.t()) :: t()
  def read(%__MODULE__{} = replies, id) when is_binary(id),
    do: %{replies | reads: Map.put_new(replies.reads, id, replies.said)}

  @doc "What was said since each message the agent has, by its ID, in order."
  @spec answers(t()) :: %{String.t() => [String.t()]}
  def answers(%__MODULE__{reads: reads, finals: finals}) do
    Map.new(reads, fn {id, at} ->
      {id, finals |> Enum.take_while(fn {_turn, _nth, n, _text} -> n > at end) |> answer()}
    end)
  end

  defp answer([]), do: []

  defp answer(finals) do
    [{_turn, nth, _n, first} | later] = Enum.reverse(finals)
    last = Enum.take(later, -@last)
    gap = if match?([{_, next, _, _} | _] when next > nth + 1, last), do: [@left_out], else: []
    [first | gap] ++ for {_turn, _nth, _n, text} <- last, do: text
  end
end
