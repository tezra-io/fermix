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

  Which words an event restates is known from those states and not read off the
  vendor's clock, so every segment is the utterance as it stands, from where it
  began: what is locked, and the guess after that. A lock may hold only the
  first words of the guess. The rest of it stands until the next guess, which
  can be a second away. An event with no words in it takes back the guess and
  nothing locked. SpaceXAI may open an event with the punctuation that ends the
  words before it (`", Coffee"`): it goes to those words, and is dropped where
  the utterance opens.

  Pure: no process, no sends.
  """

  alias FermixCore.Transcription.Segment

  @typedoc "How settled an event's words are."
  @type kind :: :guess | :lock | :settle

  @typedoc "The utterance being spoken: where it starts, what is locked in it, and the guess after that."
  @type t :: %__MODULE__{t0_ms: nil | non_neg_integer(), locked: String.t(), guess: String.t()}

  defstruct t0_ms: nil, locked: "", guess: ""

  @opening ~r/^[.,;:!?…]+(\s+|$)/u

  @doc "The segment to send for one event, or `:none`, and the tail after it."
  @spec put(t(), kind(), Segment.t()) :: {Segment.t() | :none, t()}
  def put(%__MODULE__{} = tail, :guess, %Segment{text: ""}), do: {:none, tail}

  def put(%__MODULE__{} = tail, :guess, %Segment{} = segment),
    do: standing(%{tail | guess: segment.text}, segment)

  def put(%__MODULE__{guess: ""} = tail, :lock, %Segment{text: ""}), do: {:none, tail}

  def put(%__MODULE__{} = tail, :lock, %Segment{text: ""} = segment),
    do: standing(%{tail | guess: ""}, %{segment | t0_ms: tail.t0_ms})

  def put(%__MODULE__{} = tail, :lock, %Segment{text: text} = segment) do
    {locked, guess} = {join(tail.locked, text), rest(tail.guess, text)}
    standing(%{tail | locked: locked, guess: guess}, segment)
  end

  def put(%__MODULE__{} = tail, :settle, %Segment{text: ""} = segment) do
    {withdrawn, _tail} = put(tail, :lock, segment)
    {withdrawn, %__MODULE__{}}
  end

  def put(%__MODULE__{} = tail, :settle, %Segment{} = segment) do
    {whole, _tail} = standing(%{tail | locked: segment.text, guess: ""}, segment)
    {%{whole | final?: true}, %__MODULE__{}}
  end

  @doc "How many words `text` has. Punctuation standing alone is none."
  @spec word_count(String.t()) :: non_neg_integer()
  def word_count(text) when is_binary(text),
    do: text |> String.split() |> Enum.count(&word?/1)

  @doc "What `text` has after its first `count` words."
  @spec beyond(String.t(), non_neg_integer()) :: String.t()
  def beyond(text, count) when is_binary(text) and is_integer(count),
    do: text |> String.split() |> skip(count) |> Enum.join(" ")

  defp skip(rest, 0), do: rest
  defp skip([], _count), do: []
  defp skip([part | rest], count), do: skip(rest, if(word?(part), do: count - 1, else: count))

  defp word?(part), do: part =~ ~r/[\p{L}\p{N}]/u

  defp standing(tail, segment) do
    tail = %{tail | t0_ms: min(tail.t0_ms || segment.t0_ms, segment.t0_ms)}
    text = join(tail.locked, tail.guess)
    t1_ms = max(tail.t0_ms, segment.t1_ms)
    {%{segment | text: text, t0_ms: tail.t0_ms, t1_ms: t1_ms, final?: false}, tail}
  end

  # By count, since the lock may have corrected the words the guess had.
  defp rest(guess, locked), do: beyond(guess, word_count(locked))

  defp join("", words), do: String.replace(words, @opening, "")
  defp join(words, ""), do: words

  defp join(before, words),
    do: if(words =~ @opening, do: before <> words, else: before <> " " <> words)
end
