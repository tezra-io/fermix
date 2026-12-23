defmodule FermixCore.Coding.Executor.HistoryPage do
  @moduledoc """
  One page of a session's history, filled from its newest item back. The row
  that opens a turn is met after the turn's items, so a page keeps the items
  whose turn it has yet to meet apart from those that have theirs.
  """
  alias FermixCore.Coding.Protocol

  # What a page holds. One item larger than that is a page of its own.
  @budget 28_000
  # The bytes a `turn_ref`, given to an item once its turn is met, adds.
  @named_bytes byte_size(~s(,"turn_ref":"")) + 43

  @typedoc """
  `open` holds the items whose turn is not met yet, in the order they ran, and
  `named` the later ones. `model` wrote the last reply of the turn not met yet,
  `models` those of the turns that are.
  """
  @type t :: %{
          open: [map()],
          named: [map()],
          count: non_neg_integer(),
          bytes: non_neg_integer(),
          model: String.t() | nil,
          models: %{optional(String.t() | nil) => String.t() | nil}
        }

  @spec new() :: t()
  def new, do: %{open: [], named: [], count: 0, bytes: 0, model: nil, models: %{}}

  @doc """
  Take one record's `items` from the last one back while they fit, up to
  `limit` on the page, and say how many of the first ones do not. `model`
  wrote the record, nil when it names none.
  """
  @spec take(t(), [map()], String.t() | nil, pos_integer()) :: {non_neg_integer(), t()}
  def take(page, items, model, limit)
      when is_map(page) and is_list(items) and is_integer(limit) and limit > 0 do
    items
    |> Enum.reverse()
    |> Enum.reduce_while({length(items), %{page | model: page.model || model}}, fn item,
                                                                                   {left, page} ->
      {item, bytes} = fit(item)

      if page.count >= limit or (page.count > 0 and page.bytes + bytes > @budget),
        do: {:halt, {left, page}},
        else: {:cont, {left - 1, put(page, item, bytes)}}
    end)
  end

  defp put(page, item, bytes) do
    %{page | open: [item | page.open], count: page.count + 1, bytes: page.bytes + bytes}
  end

  defp fit(item) do
    bytes = sent(item)

    if bytes > Protocol.item_bytes() do
      gap = %{kind: "gap", reason: "item_too_large"}
      gap = Map.merge(gap, Map.take(item, [:item_id, :turn_ref]))
      {gap, sent(gap)}
    else
      {item, bytes}
    end
  end

  defp sent(item), do: byte_size(Jason.encode!(item)) + 1 + @named_bytes

  @doc """
  The turn of the items taken since the last one met: nil when it cannot be
  told. A turn met again keeps the model it was met with.
  """
  @spec met(t(), String.t() | nil) :: t()
  def met(page, ref) when is_map(page) and (is_binary(ref) or is_nil(ref)) do
    models = Map.put_new(page.models, ref, page.model)
    %{page | open: [], named: in_turn(page.open, ref) ++ page.named, model: nil, models: models}
  end

  @doc "`items` in the turn `ref`, but for those already in one or outside any."
  @spec in_turn([map()], String.t() | nil) :: [map()]
  def in_turn(items, nil) when is_list(items), do: items

  def in_turn(items, ref) when is_list(items) and is_binary(ref),
    do: Enum.map(items, &Map.put_new(&1, :turn_ref, ref))

  @doc "`items` outside any turn, whichever is met next."
  @spec outside([map()]) :: [map()]
  def outside(items) when is_list(items), do: Enum.map(items, &Map.put(&1, :turn_ref, nil))

  @doc """
  The page's items, in the order they ran, and the turns they ran in, each
  with the model that wrote the last of its replies read here.
  """
  @spec shown(t()) :: {[map()], [%{turn_ref: String.t(), model: String.t() | nil}]}
  def shown(page) when is_map(page) do
    items = Enum.map(page.open ++ page.named, &if(&1[:turn_ref], do: &1, else: unnamed(&1)))
    refs = for %{turn_ref: ref} <- items, uniq: true, do: ref
    {items, for(ref <- refs, do: %{turn_ref: ref, model: page.models[ref]})}
  end

  defp unnamed(item), do: Map.delete(item, :turn_ref)
end
