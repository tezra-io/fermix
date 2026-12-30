defmodule FermixCore.Coding.Executor.Replies do
  @moduledoc """
  What a Fermix turn has said since it read each message another session sent
  it, which is the answer that goes back as the turn ends.

  A steer its agent had not read when a native turn ended runs as a further
  native turn of the same Fermix turn, so one turn can answer several readers
  with several final replies. The answer to a message is the last reply of
  every native turn since it was read, in order: an earlier one was written
  before the agent had the message.
  """
  defstruct said: 0, finals: [], reads: %{}

  @typep final :: {String.t() | nil, pos_integer(), String.t()}
  @opaque t :: %__MODULE__{
            said: non_neg_integer(),
            finals: [final()],
            reads: %{String.t() => non_neg_integer()}
          }

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Native turn `turn` gave the whole reply `text`, its last one so far."
  @spec said(t(), String.t() | nil, String.t()) :: t()
  def said(%__MODULE__{said: n, finals: finals} = replies, turn, text)
      when (is_binary(turn) or is_nil(turn)) and is_binary(text) do
    earlier = if match?([{^turn, _, _} | _], finals), do: tl(finals), else: finals
    %{replies | said: n + 1, finals: [{turn, n + 1, text} | earlier]}
  end

  @doc "The agent has message `id` from here on."
  @spec read(t(), String.t()) :: t()
  def read(%__MODULE__{} = replies, id) when is_binary(id),
    do: %{replies | reads: Map.put_new(replies.reads, id, replies.said)}

  @doc "What was said since each message the agent has, by its ID, in order."
  @spec answers(t()) :: %{String.t() => [String.t()]}
  def answers(%__MODULE__{reads: reads, finals: finals}) do
    Map.new(reads, fn {id, at} ->
      {id, for({_turn, n, text} <- Enum.reverse(finals), n > at, do: text)}
    end)
  end
end
