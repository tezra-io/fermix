defmodule FermixCore.Coding.Usage do
  @moduledoc """
  What is left of the owner's plan with a coding harness, in one form for them all. Its
  numbers are the harness's own, as it answers (`c:FermixCore.Coding.Harness.usage/2`) and as it
  says unasked in a turn (`c:FermixCore.Coding.Harness.usage_note/1`): Fermix adds nothing up and
  estimates nothing.

  The form is all that is kept of a harness's answer, so nothing else of it can leave the
  computer: no account, no money, no list of where the plan was used, and no ID the harness has
  for a limit. An app hears of a whole answer by `told/2`, and of the limits a turn ran into
  (`reached/2`) by `lines/1`: one form of a limit for both.

  An answer that could not be read is `:unreadable`. It has no limit and no number, whatever
  was read before it.

  An app hears of a plan only when it says that it draws it (`told_to?/1`). For any other no harness
  is asked, but for a turn refused at a limit, or that may have been, whose own limits every app
  that reads it is told.
  """

  alias FermixCore.Coding.AppWords

  # Close to a limit, for a harness that does not mark its own.
  @close 75
  @marks [:ok, :close, :used_up]
  @mark_words Enum.map(@marks, &Atom.to_string/1)
  # More limits than any plan has. An answer with more is none that Fermix knows.
  @most 32
  # Longer than any name of a model.
  @label_bytes 200
  @lengths [{10_080, "week"}, {1_440, "day"}, {60, "hour"}, {1, "minute"}]

  @typedoc """
  The model a limit is for, where it is for one alone, or for one family of them. `label` is the
  harness's own shown name for it. `names` are the program's own names of the models that the limit
  surely counts for (`model` or `resolved` in `t:FermixCore.Coding.Harness.facts/0`), and none
  where the answer does not say: a label that looks alike is a guess.
  """
  @type model :: %{label: String.t(), names: [String.t()]}

  @typedoc """
  One limit of the plan:

    * `minutes`: the length of time it covers.
    * `model`: the one it is for, nil where it counts for every model.
    * `used`: the share used, of 100.
    * `opens_at`: when it opens again, in Unix seconds, nil where the harness does not say.
    * `mark`: `:used_up` where the harness will not go on. It is `:close` where the harness marks it
      itself, or from three quarters used where it marks none (`mark/1`), and where a full
      limit is carried on past by paid use. Else it is `:ok`.
  """
  @type limit :: %{
          minutes: pos_integer(),
          model: model() | nil,
          used: 0..100,
          opens_at: non_neg_integer() | nil,
          mark: :ok | :close | :used_up
        }

  @typedoc """
  What a harness answers: the limits of the plan. One that names no model in them, only families,
  says `:labels_cover_all` with them where every model it has is of one of those.
  """
  @type answer :: [limit()] | {:labels_cover_all, [limit()]}

  @typedoc """
  What was read of a plan, and when. `labels_cover_all` is there where the harness said so of its
  answer: the labels of its limits cover every model between them, so where each of them has
  nothing left, no model has (`reached/2`). No app is told that.
  """
  @type t ::
          %{
            required(:state) => :read,
            required(:read_at) => non_neg_integer(),
            required(:limits) => [limit()],
            optional(:labels_cover_all) => true
          }
          | %{state: :unreadable, read_at: non_neg_integer()}

  @doc "That answer, held to the form, limit for limit (`limit/1`)."
  @spec answer(answer()) :: answer()
  def answer({:labels_cover_all, limits}) when is_list(limits),
    do: {:labels_cover_all, answer(limits)}

  def answer(limits) when is_list(limits), do: Enum.map(limits, &limit/1)

  @doc "The answer a harness gave, read at that time."
  @spec read(answer(), non_neg_integer()) :: t()
  def read({:labels_cover_all, limits}, at),
    do: limits |> read(at) |> Map.put(:labels_cover_all, true)

  def read(limits, at) when is_list(limits) and is_integer(at) and at >= 0,
    do: %{state: :read, read_at: at, limits: limits}

  @doc "An answer that could not be read, or that never came, at that time."
  @spec unreadable(non_neg_integer()) :: t()
  def unreadable(at) when is_integer(at) and at >= 0, do: %{state: :unreadable, read_at: at}

  @doc "That limit, held to the form: one with anything else in it, or less, raises."
  @spec limit(limit()) :: limit()
  def limit(%{minutes: minutes, model: model, used: used, opens_at: at, mark: mark} = limit)
      when map_size(limit) == 5 and is_integer(minutes) and minutes > 0 and used in 0..100 and
             (is_nil(at) or (is_integer(at) and at >= 0)) and mark in @marks do
    %{limit | model: model(model)}
  end

  defp model(nil), do: nil

  defp model(%{label: label, names: names} = model)
       when map_size(model) == 2 and byte_size(label) in 1..@label_bytes and is_list(names),
       do: model

  @doc "The mark of a share whose harness has none of its own: close from three quarters."
  @spec mark(0..100) :: :ok | :close
  def mark(used) when used in 0..100, do: if(used >= @close, do: :close, else: :ok)

  @doc "A share as the form has it, of a harness's own number of 100."
  @spec share(term()) :: {:ok, 0..100} | :error
  def share(number) when is_number(number) and number >= 0, do: {:ok, min(trunc(number), 100)}
  def share(_none), do: :error

  @doc "A harness's own shown name, as the form has it: a few words, and no text of any length."
  @spec label(term()) :: {:ok, String.t()} | :error
  def label(words) when is_binary(words) and byte_size(words) in 1..@label_bytes, do: {:ok, words}
  def label(_none), do: :error

  @doc "A time as the form has it: none, Unix seconds, or a date and time in ISO 8601."
  @spec time(term()) :: {:ok, non_neg_integer() | nil} | :error
  def time(at) when is_nil(at) or (is_integer(at) and at >= 0), do: {:ok, at}

  def time(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _offset} -> {:ok, DateTime.to_unix(time)}
      {:error, _reason} -> :error
    end
  end

  def time(_none), do: :error

  @doc """
  The limits that `read` makes of a harness's own rows. A row it does not know (`:error`) leaves
  the whole answer unread: a list without it would say that nothing else is close. `:none` is a
  row that is known to be no limit of a plan's models, and is left out.
  """
  @spec each([term()], (term() -> {:ok, limit()} | :none | :error)) ::
          {:ok, [limit()]} | {:error, :unknown_form}
  def each(rows, read) when is_list(rows) and is_function(read, 1) do
    limits = rows |> Enum.take(@most + 1) |> Enum.map(read)

    if length(limits) > @most or :error in limits,
      do: {:error, :unknown_form},
      else: {:ok, for({:ok, limit} <- limits, do: limit)}
  end

  @doc "Whether an app draws both alike: the time one was read draws nothing by itself."
  @spec same?(t() | nil, t() | nil) :: boolean()
  def same?(one, other), do: drawn(one) == drawn(other)

  defp drawn(nil), do: nil
  defp drawn(%{state: _} = usage), do: Map.drop(usage, [:read_at, :labels_cover_all])

  @doc """
  Whether the app of `scope` draws what is left of a plan, which it says in its hello
  (`usage_v`), and its home says for it to a linked computer.
  """
  @spec told_to?(%{required(:opts) => keyword(), optional(atom()) => term()}) :: boolean()
  def told_to?(%{opts: opts} = scope) when is_list(opts), do: AppWords.draws?(scope, :usage)

  @doc """
  What an app is told of it. `ids` answers which model rows of the same answer go by any of
  the program's names it is given; without it, as on a harness's entry, no row is named.
  """
  @spec told(t(), ([String.t()] -> [String.t()]) | nil) :: map()
  def told(usage, ids \\ nil)
  def told(%{state: :unreadable} = usage, _ids), do: Map.take(usage, [:state, :read_at])

  def told(%{state: :read, read_at: at, limits: limits}, ids)
      when is_nil(ids) or is_function(ids, 1),
      do: %{state: :read, read_at: at, limits: Enum.map(limits, &line(&1, ids))}

  @doc """
  Whether `said` is what `told/1` makes, as a linked computer's JSON brings it: an app is passed
  that computer's words only in the form its own computer would use, with nothing beside it.
  """
  @spec told?(term()) :: boolean()
  def told?(%{"state" => "unreadable", "read_at" => at} = said),
    do: map_size(said) == 2 and seconds?(at)

  def told?(%{"state" => "read", "read_at" => at, "limits" => limits} = said),
    do:
      map_size(said) == 3 and seconds?(at) and is_list(limits) and length(limits) <= @most and
        Enum.all?(limits, &line?/1)

  def told?(_other), do: false

  defp line?(%{"length" => length, "used" => used, "mark" => mark} = line) do
    more = Map.drop(line, ~w(length used mark))

    words?(length) and used in 0..100 and mark in @mark_words and
      Enum.all?(more, fn
        {"opens_at", at} -> seconds?(at)
        {"model", label} -> words?(label)
        _other -> false
      end)
  end

  defp line?(_other), do: false

  defp words?(words), do: is_binary(words) and byte_size(words) in 1..@label_bytes
  defp seconds?(at), do: is_integer(at) and at >= 0

  defp line(limit, ids) do
    opens = if limit.opens_at, do: %{opens_at: limit.opens_at}, else: %{}

    %{length: length_words(limit.minutes), used: limit.used, mark: limit.mark}
    |> Map.merge(opens)
    |> Map.merge(counts_for(limit.model, ids))
  end

  defp counts_for(nil, _ids), do: %{}
  defp counts_for(%{label: label}, nil), do: %{model: label}
  defp counts_for(%{label: label, names: names}, ids), do: %{model: label, model_ids: ids.(names)}

  @doc """
  The limits that a turn ran into which its harness refused at one, as `usage` was answered after
  it: those used up that count for the turn, in the answer's order. `model` is what the turn ran
  on, by the program's own name for it, nil where that is not known. A limit for every model
  counts. One for a model alone counts only where its `names` have that very name: a label, a
  family or a part of a name proves nothing. One with no names counts only where its answer's
  labels cover every model (`labels_cover_all`) and each of them has a limit that is used up: then
  the turn's model, whichever it is, has nothing left. None where no answer came, where it could
  not be read, and where nothing is used up, as when too many requests came at once.
  """
  @spec reached(t() | nil, String.t() | nil) :: [limit()]
  def reached(%{state: :read, limits: limits} = usage, model)
      when is_binary(model) or is_nil(model) do
    full = Enum.filter(limits, &(&1.mark == :used_up))
    full_labels = labels(full)

    none_left? =
      is_map_key(usage, :labels_cover_all) and Enum.all?(labels(limits), &(&1 in full_labels))

    Enum.filter(full, &counts?(&1.model, model, none_left?))
  end

  def reached(%{state: :unreadable}, model) when is_binary(model) or is_nil(model), do: []
  def reached(nil, model) when is_binary(model) or is_nil(model), do: []

  defp labels(limits), do: for(%{model: %{label: label}} <- limits, do: label)

  defp counts?(nil, _model, _none_left?), do: true
  defp counts?(%{names: []}, _model, none_left?), do: none_left?
  defp counts?(%{names: names}, model, _none_left?), do: model in names

  @doc "These limits as an app is told of an agent's, with no row of a menu named."
  @spec lines([limit()]) :: [map()]
  def lines(limits) when is_list(limits), do: Enum.map(limits, &line(&1, nil))

  @doc "Whether `said` is what `lines/1` makes of one limit or more, read back from JSON."
  @spec lines?(term()) :: boolean()
  def lines?(said),
    do: is_list(said) and length(said) in 1..@most and Enum.all?(said, &line?/1)

  @doc "A length of time in words, by its longest whole unit: `Week`, `5 hours`."
  @spec length_words(pos_integer()) :: String.t()
  def length_words(minutes) when is_integer(minutes) and minutes > 0 do
    {unit, word} = Enum.find(@lengths, fn {unit, _word} -> rem(minutes, unit) == 0 end)

    case div(minutes, unit) do
      1 -> String.capitalize(word)
      many -> "#{many} #{word}s"
    end
  end
end
