defmodule FermixCore.Transcription.Segment do
  @moduledoc """
  One finalized (or interim) span of transcribed speech from a stream session.

  `t0_ms`/`t1_ms` are milliseconds from **stream start**, derived from the
  session's sample-count clock (`div(samples * 1000, 16_000)`) and never from
  wall clock — a stalled uplink must not shift a segment's place in the
  transcript. `final?` says whether the span is settled: it is always `true` on
  a stream `FermixCore.Transcription.open_stream/2` opened, and `false` on a
  live one (`open_live/2`) while a later segment may still revise its words.
  `join?` says whether its first word is written with no space before it, after
  the text before the span (Chinese, Japanese, Thai, ...); only the on-device
  backend knows, and every other leaves it `false`. `words` is `nil` for
  backends that return no word timings.

  There is no constructor: the producers (the chunked adapter and the native
  streamers) build the struct directly and carry the guards, so the invariants
  `t1_ms >= t0_ms` and a non-empty binary `text` are enforced where the values
  are computed. Only a live stream sends an empty text: it takes back words it
  sent from `t0_ms` on (`FermixCore.Transcription.LiveText`).
  """

  @enforce_keys [:text, :t0_ms, :t1_ms]
  defstruct [:text, :t0_ms, :t1_ms, final?: true, join?: false, words: nil]

  @typedoc "Optional per-word timing: text plus millisecond bounds relative to stream start."
  @type word :: %{text: String.t(), t0_ms: non_neg_integer(), t1_ms: non_neg_integer()}

  @type t :: %__MODULE__{
          text: String.t(),
          t0_ms: non_neg_integer(),
          t1_ms: non_neg_integer(),
          final?: boolean(),
          join?: boolean(),
          words: [word()] | nil
        }
end
