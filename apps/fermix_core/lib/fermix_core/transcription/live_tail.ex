defmodule FermixCore.Transcription.LiveTail do
  @moduledoc """
  Turns what a vendor says about its last words into segments
  `FermixCore.Transcription.LiveText` composes without a word lost or doubled.

  A vendor sends words in up to three states, and each restates some of what
  went before it:

    * `:guess` - the newest words, which the next event may change;
    * `:lock` - a stretch whose words will not change, in an utterance still
      being spoken. SpaceXAI repeats it in the utterance's last event, so it is
      not settled yet;
    * `:settle` - an utterance, whole.

  Which words an event restates is known from those states, so it is not read
  off the vendor's clock alone: a segment never starts after the words it
  restates, however the vendor times it. An event with no words in it takes
  back the guess and nothing locked.

  Pure: no process, no sends.
  """

  alias FermixCore.Transcription.Segment

  @typedoc "How settled an event's words are."
  @type kind :: :guess | :lock | :settle

  @typedoc "Where the guess that stands starts, and where the utterance does."
  @type t :: %__MODULE__{guess: nil | non_neg_integer(), utterance: nil | non_neg_integer()}

  defstruct guess: nil, utterance: nil

  @doc "The segment to send for one event, or `:none`, and the tail after it."
  @spec put(t(), kind(), Segment.t()) :: {Segment.t() | :none, t()}
  def put(%__MODULE__{} = tail, :guess, %Segment{text: ""}), do: {:none, tail}

  def put(%__MODULE__{} = tail, :guess, %Segment{} = segment) do
    t0_ms = earliest(tail.guess, segment.t0_ms)
    {unsettled(segment, t0_ms), %{open(tail, t0_ms) | guess: t0_ms}}
  end

  def put(%__MODULE__{} = tail, :lock, %Segment{text: ""} = segment),
    do: {withdrawn(tail.guess, segment), %{tail | guess: nil}}

  def put(%__MODULE__{} = tail, :lock, %Segment{} = segment) do
    t0_ms = earliest(tail.guess, segment.t0_ms)
    {unsettled(segment, t0_ms), %{open(tail, t0_ms) | guess: nil}}
  end

  def put(%__MODULE__{} = tail, :settle, %Segment{text: ""} = segment),
    do: {withdrawn(tail.guess, segment), %__MODULE__{}}

  def put(%__MODULE__{} = tail, :settle, %Segment{} = segment) do
    t0_ms = earliest(tail.utterance, segment.t0_ms)
    {%{segment | t0_ms: t0_ms, final?: true}, %__MODULE__{}}
  end

  defp open(tail, t0_ms), do: %{tail | utterance: earliest(tail.utterance, t0_ms)}

  defp earliest(nil, t0_ms), do: t0_ms
  defp earliest(standing, t0_ms), do: min(standing, t0_ms)

  defp unsettled(segment, t0_ms), do: %{segment | t0_ms: t0_ms, final?: false}

  defp withdrawn(nil, _segment), do: :none

  defp withdrawn(guess, segment),
    do: %{segment | t0_ms: guess, t1_ms: max(guess, segment.t1_ms), final?: false}
end
