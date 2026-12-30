defmodule FermixCore.Transcription.LiveText do
  @moduledoc """
  The whole text of a live transcription stream, composed from its segments by
  the rule `FermixCore.Transcription.StreamSession` states.

  A segment replaces every unsettled one that starts at or after its own
  `t0_ms`, and never a settled one, so a vendor that revises its last words,
  one that settles them, and one that settles a sentence in pieces and then
  repeats it whole (SpaceXAI) all compose the same way, with no word twice.

  Pure: no process, no sends.
  """

  alias FermixCore.Transcription.Segment

  @typedoc "What was heard, newest first: each piece's start, words and whether it is settled."
  @opaque t :: [{non_neg_integer(), String.t(), boolean()}]

  @doc "Nothing heard yet."
  @spec new() :: t()
  def new, do: []

  @doc "What is heard once `segment` arrived."
  @spec put(t(), Segment.t()) :: t()
  def put(heard, %Segment{text: text, t0_ms: t0_ms, final?: final?}) when is_list(heard) do
    kept = Enum.drop_while(heard, fn {at, _text, settled?} -> not settled? and at >= t0_ms end)
    if text == "", do: kept, else: [{t0_ms, text, final?} | kept]
  end

  @doc "Every word heard so far, in order."
  @spec text(t()) :: String.t()
  def text(heard) when is_list(heard),
    do: heard |> Enum.reverse() |> Enum.map_join(" ", fn {_at, text, _settled?} -> text end)
end
