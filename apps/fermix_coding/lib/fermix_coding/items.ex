defmodule FermixCoding.Items do
  @moduledoc """
  The one form of what a session shows. Each harness's driver makes the items of its own
  records from the parts here (`c:FermixCoding.Driver.items/3`), and the live drivers,
  history and the tail all call that, so an item followed live is the item history gives:
  the same kind, the same ID and the same fields. A driver names every record it shows, so
  neither raw reasoning nor opaque vendor metadata can pass through as an unknown item.
  The items are what the desktop reads; `phone/1` takes from that what a phone reads.
  """
  alias FermixCoding.AttachedFiles
  alias FermixCoding.Change
  alias FermixCoding.SessionMessage
  alias FermixCoding.Text

  # A message is shown whole. Its text is bounded only so that one item always
  # fits one Code line: by its own size, and by the size JSON gives it, which
  # writes a control character as six bytes.
  @text_bytes 262_144
  @json_bytes 600_000
  # The two around a text's JSON.
  @quotes 2
  @phone_hidden ~w(summary usage)
  @phone_dropped ~w(summary command files)

  @doc "A record's items as that app reads them."
  @spec shown([map()], :phone | :desktop) :: [map()]
  def shown(items, :desktop) when is_list(items), do: items
  def shown(items, :phone) when is_list(items), do: Enum.flat_map(items, &phone/1)

  @doc """
  The owner's message, or another session's, as history shows it once the
  agent has written it down: `text` cut as any item's is, and `files`, its
  attachments in the order history gives them.
  """
  @spec message(String.t(), [map()]) :: map()
  def message(text, files) when is_binary(text) and is_list(files) do
    [item] = text |> asked() |> chips(files)
    item
  end

  @doc """
  What a phone reads of an item: what kind of call ran, never its command,
  files or words, and no reasoning summary or token count. What an edit
  changed it reads as a desktop does (`FermixCoding.Change`). Takes an item
  with atom keys, as a page gives it, or string keys, as the live view keeps
  it.
  """
  @spec phone(map()) :: [map()]
  def phone(item) when is_map(item) do
    if to_string(item[:kind] || item["kind"]) in @phone_hidden,
      do: [],
      else: [Map.reject(item, fn {key, _} -> to_string(key) in @phone_dropped end)]
  end

  @doc """
  The owner's message: its words, then the files it carried as chips on its last words.
  Those are each picture by kind, since the agent keeps no name for it, then each file
  named in the block Fermix added after the words. That block is taken out only where it
  names copies in `copies`, the folder Fermix copies a message's files into: with none
  known, or any other named, the text is the owner's. `other` makes the items of a block
  that is no text.
  """
  @spec owner([term()], String.t() | nil, (term() -> [map()])) :: [map()]
  def owner(blocks, copies, other) when is_list(blocks) and is_function(other, 1) do
    pictures = for block <- blocks, picture?(block), do: %{kind: "picture"}
    {items, files} = Enum.flat_map_reduce(blocks, [], &said(&1, &2, copies, other))
    chips(items, pictures ++ files)
  end

  defp said(text, files, copies, _other) when is_binary(text), do: words(text, files, copies)

  defp said(%{"type" => "text", "text" => text}, files, copies, _other),
    do: words(text, files, copies)

  defp said(block, files, _copies, other), do: {other.(block), files}

  defp words(text, files, copies) do
    {shown, named} = AttachedFiles.detach(text, copies)
    {asked(shown), files ++ Enum.map(named, &%{kind: "file", name: &1})}
  end

  # What the agent was asked: the owner's words, or another session's with who
  # sent them. What Fermix wrote around those is the agent's, and never shown.
  defp asked(text) do
    case SessionMessage.read(text) do
      {:ok, message} -> [received(message)]
      :error -> text("user", text)
    end
  end

  @doc "Another session's message, with who sent it (`t:FermixCoding.SessionMessage.received/0`)."
  @spec received(SessionMessage.received()) :: map()
  def received(%{from: from, text: text}) do
    {shown, cut?} = whole(text)
    item = %{kind: "user", text: shown, from: from}
    if cut?, do: Map.put(item, :truncated, true), else: item
  end

  defp picture?(%{"type" => type}), do: type in ~w(image localImage)
  defp picture?(_), do: false

  defp chips(items, []), do: items

  defp chips(items, chips) do
    case Enum.find_index(Enum.reverse(items), &(&1.kind == "user")) do
      nil -> items ++ [%{kind: "user", text: "", attachments: chips}]
      n -> List.update_at(items, length(items) - 1 - n, &Map.put(&1, :attachments, chips))
    end
  end

  @doc """
  A step with what it did, as `FermixCoding.Calls` says it. Every app counts a call by its
  category and server. Only the desktop reads what it ran (`phone/1`).
  """
  @spec described(map(), map()) :: map()
  def described(step, words) when is_map(step) and is_map(words),
    do: Map.merge(step, Map.new(words, fn {key, value} -> {field(key), value} end))

  defp field("category"), do: :category
  defp field("count"), do: :count
  defp field("summary"), do: :summary
  defp field("server"), do: :server

  @doc "What the step that ends an edit says it changed, live and in history."
  @spec changed(map(), [Change.t()]) :: map()
  def changed(step, []) when is_map(step), do: step
  def changed(step, files) when is_map(step), do: Map.put(step, :change, Change.shown(files))

  @doc "An item that is a text, `[]` where there is none."
  @spec text(String.t(), term()) :: [map()]
  def text(kind, text) when is_binary(text) and byte_size(text) > 0 do
    case whole(text) do
      {shown, false} -> [%{kind: kind, text: shown}]
      {shown, true} -> [%{kind: kind, text: shown, truncated: true}]
    end
  end

  def text(_, _), do: []

  @doc """
  A message's text as every item carries it, and whether it was cut: whole up
  to #{@text_bytes} bytes, cut at a whole character past them. A text whose
  JSON would pass #{@json_bytes} bytes is cut to one that cannot.
  """
  @spec whole(String.t()) :: {String.t(), boolean()}
  def whole(text) when is_binary(text) and byte_size(text) * 6 <= @json_bytes, do: {text, false}

  def whole(text) when is_binary(text) do
    shown = Text.cut(text, @text_bytes)

    shown =
      if byte_size(Jason.encode!(shown)) <= @json_bytes,
        do: shown,
        else: Text.cut(shown, div(@json_bytes, 6))

    {shown, byte_size(shown) < byte_size(text)}
  end

  @doc """
  `text`, whose JSON is `json` bytes long, with `more` written after it, as
  `whole/1` bounds it: the text, its JSON's length and whether it was cut. Only
  `more` is measured, so a text that arrives in parts is measured once in all.
  """
  @spec grown(String.t(), non_neg_integer(), String.t()) ::
          {String.t(), non_neg_integer(), boolean()}
  def grown(text, json, more) when is_binary(text) and is_integer(json) and is_binary(more) do
    text = text <> more
    json = json + byte_size(Jason.encode!(more)) - @quotes

    if byte_size(text) <= @text_bytes and json + @quotes <= @json_bytes do
      {text, json, false}
    else
      {shown, cut?} = whole(text)
      {shown, json, cut?}
    end
  end
end
