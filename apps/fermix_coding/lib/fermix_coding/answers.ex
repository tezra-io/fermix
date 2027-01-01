defmodule FermixCoding.Answers do
  @moduledoc """
  What the owner answered when their harness asked them something: each question with the
  answers it got, in the order they were asked, and what they noted beside them. Its driver
  reads its harness's own form of it, and history and the live view both build it here.
  """
  alias FermixCoding.Items
  alias FermixCoding.Text

  # As many questions, and answers to one, as a card has of fields and options.
  @most 12
  @several 24
  # A question and a note are bounded each, and the answers to one question together, so an
  # item with every one of them as long as it can be still fits its page, whatever they hold.
  @text_bytes 2_048
  @answers_bytes 4_096

  @typedoc "A question as its harness keeps it, never an empty one. One left open has no answers."
  @type asked :: %{question: String.t(), answers: [String.t()], note: String.t() | nil}

  @doc """
  The fields of the item that shows what was answered: `questions`, the first #{@most} of
  them, and `question_count`, how many there were. A question says `cut` where its words, an
  answer or its note is not whole.
  """
  @spec of([asked(), ...]) :: %{questions: [map()], question_count: pos_integer()}
  def of([_ | _] = asked) do
    %{questions: asked |> Enum.take(@most) |> Enum.map(&shown/1), question_count: length(asked)}
  end

  @doc """
  The owner's message that held the answers, for a harness that takes them as one. Its text
  is the answers alone, one a line, every one of them and as whole as any message's.
  """
  @spec message([asked(), ...]) :: map()
  def message([_ | _] = asked) do
    given = asked |> Enum.flat_map(& &1.answers) |> Enum.reject(&blank?/1)
    {text, cut?} = given |> Enum.join("\n") |> Items.whole()
    item = Map.merge(%{kind: "user", text: text}, of(asked))
    if cut?, do: Map.put(item, :truncated, true), else: item
  end

  defp shown(%{question: question, answers: answers, note: note}) do
    given = Enum.reject(answers, &blank?/1)
    note = if is_binary(note) and not blank?(note), do: note

    view = %{
      text: Text.cut(question, @text_bytes),
      answers: given |> Enum.take(@several) |> fitted(),
      note: note && Text.cut(note, @text_bytes)
    }

    whole? = view == %{text: question, answers: given, note: note}
    view = Map.reject(view, fn {_key, value} -> value in [nil, []] end)
    if whole?, do: view, else: Map.put(view, :cut, true)
  end

  defp blank?(text), do: String.trim(text) == ""

  # Whole answers as far as they fit together. Only the first is ever cut, since a later
  # one's first letters would read as an answer of their own.
  defp fitted([]), do: []

  defp fitted([first | more]) do
    first = Text.cut(first, @answers_bytes)

    {kept, _left} =
      Enum.reduce_while(more, {[first], @answers_bytes - byte_size(first)}, fn answer,
                                                                               {kept, left} ->
        size = byte_size(answer)
        if size <= left, do: {:cont, {[answer | kept], left - size}}, else: {:halt, {kept, left}}
      end)

    Enum.reverse(kept)
  end
end
