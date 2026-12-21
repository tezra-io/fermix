defmodule FermixCore.Realtime.LiveTranscript do
  @moduledoc """
  The rolling, timestamped transcript of one Live call.

  Live's delegation event carries an id and an offset — no task text. The only
  description of what the operator actually asked for is this buffer, so it is
  what a delegation's request is built from.

  Fragments are stored VERBATIM. Live's transcript deltas already carry their
  own spacing, so trimming a fragment or inserting a separator corrupts the
  sentence the backend is about to act on ("book the room" becomes "booktheroom"
  or "book  the  room"). Speaker, `start_ms` and `end_ms` are kept because user
  and assistant speech overlap and a delegation is scoped by time, not by turn.

  The buffer is bounded to the most recent 128 fragments: a call runs for
  minutes and a delegation only ever reads a recent window, so an unbounded
  buffer would grow for nothing.
  """

  alias FermixCore.Realtime.CallGoodbye

  @max_fragments 128

  # A delegation is created a moment AFTER the speech that caused it, and the
  # transcript delta for that speech may still be in flight. A user fragment
  # that ended within this much of the delegation offset is the sentence being
  # delegated; nothing at all within it means the request has no context yet.

  @type speaker :: :user | :assistant

  @type fragment :: %{
          speaker: speaker(),
          delta: String.t(),
          start_ms: non_neg_integer(),
          end_ms: non_neg_integer()
        }

  @type t :: %__MODULE__{fragments: [fragment()]}

  defstruct fragments: []

  @doc "An empty transcript."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Append one verbatim transcript delta. Newest fragments win the bound."
  @spec append(t(), speaker(), String.t(), non_neg_integer(), non_neg_integer()) :: t()
  def append(%__MODULE__{} = transcript, speaker, delta, start_ms, end_ms)
      when speaker in [:user, :assistant] and is_binary(delta) and
             is_integer(start_ms) and start_ms >= 0 and
             is_integer(end_ms) and end_ms >= 0 do
    fragment = %{speaker: speaker, delta: delta, start_ms: start_ms, end_ms: end_ms}
    %{transcript | fragments: Enum.take([fragment | transcript.fragments], @max_fragments)}
  end

  @doc "The fragments held right now, oldest first."
  @spec fragments(t()) :: [fragment()]
  def fragments(%__MODULE__{fragments: fragments}), do: Enum.reverse(fragments)

  @doc """
  Speaker-labelled text for everything that ended inside
  `[offset_ms - window_ms, ∞)`, ordered by `start_ms`.

  Consecutive fragments from the same speaker are concatenated verbatim into one
  line, so the backend reads sentences rather than syllables.
  """
  @spec context_since(t(), non_neg_integer(), pos_integer()) :: String.t()
  def context_since(%__MODULE__{} = transcript, offset_ms, window_ms)
      when is_integer(offset_ms) and offset_ms >= 0 and is_integer(window_ms) and window_ms > 0 do
    transcript
    |> fragments()
    |> Enum.filter(&(&1.end_ms >= offset_ms - window_ms))
    |> labelled()
  end

  @doc """
  Speaker-labelled text, as `context_since/3` writes it, for everything that
  ended after `since_ms`, or everything held when `since_ms` is `nil`.

  What a hand-off in the chat's conversation sends and persists (M56 §4.1):
  the exchange since the previous hand-off, however long ago it was, rather
  than a window that overlaps the request before it. Bounded by the buffer:
  speech older than the newest 128 fragments is no longer here to read.
  """
  @spec exchange_since(t(), non_neg_integer() | nil) :: String.t()
  def exchange_since(%__MODULE__{} = transcript, since_ms)
      when is_nil(since_ms) or (is_integer(since_ms) and since_ms >= 0) do
    transcript
    |> fragments()
    |> Enum.filter(&(is_nil(since_ms) or &1.end_ms > since_ms))
    |> labelled()
  end

  @doc "When the newest speech held, anyone's, ended, or `nil` before anyone spoke."
  @spec latest_end_ms(t()) :: non_neg_integer() | nil
  def latest_end_ms(%__MODULE__{fragments: fragments}) do
    fragments
    |> Enum.map(& &1.end_ms)
    |> Enum.max(fn -> nil end)
  end

  @doc "When the operator last stopped speaking, or `nil` if they never did."
  @spec latest_user_end_ms(t()) :: non_neg_integer() | nil
  def latest_user_end_ms(%__MODULE__{fragments: fragments}) do
    fragments
    |> Enum.filter(&(&1.speaker == :user))
    |> Enum.map(& &1.end_ms)
    |> Enum.max(fn -> nil end)
  end

  @doc """
  What the operator said after `since_ms`: their fragments that ended later,
  oldest first, concatenated verbatim. The spoken answer to a question Fermix
  asked (`Capabilities.AccessGate`), so assistant speech is never part of it.
  """
  @spec user_text_since(t(), non_neg_integer()) :: String.t()
  def user_text_since(%__MODULE__{} = transcript, since_ms)
      when is_integer(since_ms) and since_ms >= 0 do
    transcript
    |> fragments()
    |> Enum.filter(&(&1.speaker == :user and &1.end_ms > since_ms))
    |> Enum.sort_by(& &1.start_ms)
    |> Enum.map_join(& &1.delta)
  end

  @doc """
  What the operator asked for in a task raised at `offset_ms` (M119, a window
  task's instruction): their latest turn, verbatim and oldest first, and of
  it only what ended after `since_ms`. Only speech begun by `offset_ms` is
  read, and assistant speech is never part of it.

  The operator's words on either side of a pause belong to separate turns
  only when the pause is longer than the continuation gap
  (`CallGoodbye.continuation_gap_ms/0`) and an assistant fragment began
  inside it, so a reply already under way that speaks on through such a
  pause ends a turn too. A pause runs from the end of their words so far to
  the start of their next fragment, so overlapping fragments of theirs have
  none, and a fragment of theirs with no end time (an `end_ms` before its
  `start_ms`) ends where it began. Only when assistant speech began is read,
  never when it ended. Assistant speech begun after their latest words, such
  as an acknowledgement, ends nothing. A question, its answer and a request
  all inside the gap are one turn.
  """
  @spec owner_request(t(), non_neg_integer(), non_neg_integer()) :: String.t()
  def owner_request(%__MODULE__{} = transcript, since_ms, offset_ms)
      when is_integer(since_ms) and since_ms >= 0 and is_integer(offset_ms) and offset_ms >= 0 do
    {owner, assistant} =
      transcript
      |> fragments()
      |> Enum.filter(&(&1.start_ms <= offset_ms))
      |> Enum.split_with(&(&1.speaker == :user))

    voice_starts = Enum.map(assistant, & &1.start_ms)

    owner
    |> Enum.map(&%{&1 | end_ms: max(&1.start_ms, &1.end_ms)})
    |> Enum.sort_by(& &1.start_ms)
    |> Enum.reduce({[], nil}, &latest_turn(&1, &2, voice_starts))
    |> elem(0)
    |> Enum.reverse()
    |> Enum.filter(&(&1.end_ms > since_ms))
    |> Enum.map_join(& &1.delta)
  end

  @doc """
  True when the operator's speech reaches the delegation: some user fragment
  ends inside the `window_ms` before `offset_ms` — the same window the request
  is built from, so a delegation that has context to read is one that can be
  submitted. Live raises a delegation seconds after the sentence that asked for
  it (observed live: a task delegated a few seconds after the operator stopped
  speaking, which a two-second lookback refused as "did not catch that"), so
  the lookback is the request window, not a guess about model latency.

  A delegation with no user speech behind it has nothing to act on, and guessing
  a consequential operation from a partial sentence is exactly what this gate
  exists to prevent.
  """
  @spec sufficient?(t(), non_neg_integer(), pos_integer()) :: boolean()
  def sufficient?(%__MODULE__{} = transcript, offset_ms, window_ms)
      when is_integer(offset_ms) and offset_ms >= 0 and is_integer(window_ms) and window_ms > 0 do
    case latest_user_end_ms(transcript) do
      nil -> false
      end_ms -> end_ms >= offset_ms - window_ms
    end
  end

  # The operator's turn so far, newest fragment first, and when their words so
  # far ended. A fragment after a pause the assistant answered starts a new one.
  defp latest_turn(fragment, {[], nil}, _voice_starts), do: {[fragment], fragment.end_ms}

  defp latest_turn(fragment, {turn, said_until_ms}, voice_starts) do
    turn = if answered_pause?(said_until_ms, fragment.start_ms, voice_starts), do: [], else: turn
    {[fragment | turn], max(said_until_ms, fragment.end_ms)}
  end

  # A pause longer than the continuation gap that the assistant began to
  # speak in.
  defp answered_pause?(from_ms, until_ms, voice_starts) do
    until_ms - from_ms > CallGoodbye.continuation_gap_ms() and
      Enum.any?(voice_starts, &(&1 >= from_ms and &1 < until_ms))
  end

  defp labelled(fragments) do
    fragments
    |> Enum.sort_by(& &1.start_ms)
    |> Enum.chunk_by(& &1.speaker)
    |> Enum.map_join("\n", &format_run/1)
  end

  defp format_run([%{speaker: speaker} | _rest] = run) do
    Atom.to_string(speaker) <> ": " <> Enum.map_join(run, & &1.delta)
  end
end
