defmodule FermixCoding.Acp.Records do
  @moduledoc """
  The records of a session, made from what an ACP program says of it. The protocol sends
  a message in pieces and a call as a change to what was said of it before, live and when
  a session is loaded alike, so both come through here and give the same records.

  A record is a message (`user` or `agent`), a thought, a call, a plan or a gap. `at` is its place
  among the records of this hearing, counted from 0: calls can end in another order than
  they began in. `id` is the program's own name for it, or a digest of one longer than an
  item may have, and is missing where the program gave none.
  """

  alias FermixCoding.Text

  @typedoc "One record, in the form `FermixCoding.Acp.Items` reads."
  @type record :: %{String.t() => term()}

  @typedoc """
  What a hearing said of a record: a message has more text, a record stands so while more
  can come, or nothing more comes for it.
  """
  @type change :: {:grew, record(), String.t()} | {:stands, record()} | {:ended, record()}

  @typedoc """
  The open message, the latest thought, the open calls by the program's ID, and those that
  ended.
  """
  @type t :: %{
          at: non_neg_integer(),
          message: record() | nil,
          thought: record() | nil,
          calls: %{String.t() => record()},
          ended: MapSet.t(String.t())
        }

  # What one item shows of a text (`FermixCoding.Items.whole/1`). A text past it takes no
  # more, and one piece brings no more than says that the text was cut.
  @text_bytes 262_144
  @piece_bytes @text_bytes + 4
  # The calls that can be open at once. The oldest is given up for one more.
  @open 64
  # The calls remembered as ended. Past them an ended call is forgotten.
  @remembered 4_096
  @id_bytes 120
  @kinds ~w(read edit delete move search execute think fetch switch_mode other)
  @over ~w(completed failed)
  @statuses ["pending", "in_progress" | @over]

  @spec new() :: t()
  def new, do: %{at: 0, message: nil, thought: nil, calls: %{}, ended: MapSet.new()}

  @doc """
  One piece of a message. Pieces are of one message while its ID stays, which the
  protocol says of them, or, where none has one, until anything else comes. The owner's text
  with no ID is whole in its one piece, which is how a program says each of their messages
  again: text that comes after it is their next message, which nothing stands before where the
  first was not answered, as one that was stopped. Only a command goes on, with its words, which
  come in a piece of their own from the space on. A picture after a message is that message's.
  """
  @spec message(t(), String.t(), map()) :: {:ok, t(), [change()]} | :error
  def message(records, role, %{"content" => %{"type" => type} = block} = piece)
      when role in ["user", "agent"] and is_binary(type) do
    id = id(piece["messageId"])

    if same?(records.message, role, id) and not whole?(records.message, block) do
      grown(records, block, [])
    else
      {left, done} = ended(records)
      opened = %{"type" => "message", "role" => role, "at" => left.at, "text" => ""}
      opened = opened |> Map.put("pictures", 0) |> identified(id)
      grown(%{left | at: left.at + 1, message: opened}, block, done)
    end
  end

  def message(_records, _role, _piece), do: :error

  defp same?(%{"role" => role} = message, role, id), do: message["id"] == id
  defp same?(_other, _role, _id), do: false

  # Where the pieces have an ID, that says which message they are of.
  defp whole?(%{"id" => _}, _block), do: false

  defp whole?(%{"role" => "user", "text" => text}, %{"type" => "text", "text" => more})
       when text != "" and is_binary(more),
       do: not (command?(text) and String.starts_with?(more, " "))

  defp whole?(_message, _block), do: false

  # A command alone, as the program says one before its words.
  defp command?("/" <> name), do: name != "" and not String.contains?(name, [" ", "\n", "\t"])
  defp command?(_text), do: false

  defp grown(%{message: message} = records, %{"type" => "text", "text" => text}, done)
       when is_binary(text) do
    # A session read back has the lines that stood between two messages at the start of
    # the second. The live message has none.
    more = if message["text"] == "", do: String.trim_leading(text, "\n"), else: text
    more = Text.cut(more, @piece_bytes)

    if more == "" or byte_size(message["text"]) > @text_bytes do
      {:ok, records, done}
    else
      message = %{message | "text" => message["text"] <> more}
      {:ok, %{records | message: message}, done ++ [{:grew, message, more}]}
    end
  end

  defp grown(_records, %{"type" => "text"}, _done), do: :error

  # A picture is counted and never kept: an item says that there was one. Any other
  # content is nothing an item shows.
  defp grown(%{message: message} = records, %{"type" => "image"}, done),
    do: {:ok, %{records | message: Map.update!(message, "pictures", &(&1 + 1))}, done}

  defp grown(records, _other, done), do: {:ok, records, done}

  @doc """
  It thinks. The record says nothing of what: it is there for its ID, which can be the first
  a turn has. One goes on while its ID stays, or, where it has none, until another record.
  """
  @spec thought(t(), map()) :: {:ok, t(), [change()]}
  def thought(%{thought: last, at: at} = records, said) when is_map(said) do
    record = identified(%{"type" => "thought", "at" => at}, id(said["messageId"]))

    if last && last["id"] == record["id"] && (last["id"] || last["at"] == at - 1),
      do: {:ok, records, [{:stands, last}]},
      else: {:ok, %{records | at: at + 1, thought: record}, [{:ended, record}]}
  end

  @doc """
  What the program says of a call: all of it, or what changed since. The message before it
  stands as it is, and can still go on under its own ID. One without an ID ended here. The
  record is nil for a call that has ended, of which nothing more is taken.
  """
  @spec call(t(), map()) :: {:ok, t(), record() | nil, [change()]} | :error
  def call(records, %{"toolCallId" => key} = said) when is_binary(key) and key != "" do
    if MapSet.member?(records.ended, key),
      do: {:ok, records, nil, []},
      else: heard(records, key, said)
  end

  def call(_records, _said), do: :error

  defp heard(records, key, said) do
    {records, before} = spoken(records)
    {records, given_up} = if records.calls[key], do: {records, []}, else: room(records)
    known = records.calls[key] || %{"type" => "call", "id" => id(key), "at" => records.at}
    next = if records.calls[key], do: records.at, else: records.at + 1
    record = Map.merge(known, told(said))
    changes = before ++ given_up

    if record["status"] in @over do
      left = %{records | at: next, calls: Map.delete(records.calls, key)}
      {:ok, forgotten(left, key), record, changes ++ [{:ended, history(record)}]}
    else
      open = %{records | at: next, calls: Map.put(records.calls, key, record)}
      {:ok, open, record, changes ++ [{:stands, record}]}
    end
  end

  defp spoken(%{message: %{"id" => _, "text" => text} = message} = records) when text != "",
    do: {records, [{:stands, message}]}

  defp spoken(%{message: %{"id" => _}} = records), do: {records, []}
  defp spoken(records), do: ended(records)

  # Fields that are missing, null or in no form the protocol knows leave what was said.
  defp told(said) do
    given = %{
      "kind" => if(said["kind"] in @kinds, do: said["kind"]),
      "status" => if(said["status"] in @statuses, do: said["status"]),
      "title" => text(said["title"]),
      "name" => text(said["name"]),
      "content" => if(is_list(said["content"]), do: said["content"]),
      "locations" => if(is_list(said["locations"]), do: said["locations"]),
      "input" => said["rawInput"],
      "asks" => if(asks?(said["rawInput"]), do: true)
    }

    Map.reject(given, fn {_key, value} -> is_nil(value) end)
  end

  defp text(text) when is_binary(text) and text != "", do: text
  defp text(_other), do: nil

  # A file that the program writes for the owner to read and to answer, which its plan is: it
  # says so of the file as it writes it.
  defp asks?(%{"ArtifactMetadata" => %{"RequestFeedback" => true}}), do: true
  defp asks?(_input), do: false

  # What a call was given is for the card that asks for it. No item shows it, and it can
  # be as long as the file an edit wrote.
  defp history(record), do: Map.delete(record, "input")

  defp forgotten(records, key) do
    if MapSet.size(records.ended) < @remembered,
      do: %{records | ended: MapSet.put(records.ended, key)},
      else: records
  end

  defp room(%{calls: calls} = records) when map_size(calls) < @open, do: {records, []}

  defp room(%{calls: calls} = records) do
    {key, oldest} = Enum.min_by(calls, fn {_key, call} -> call["at"] end)
    {%{records | calls: Map.delete(calls, key)}, [{:ended, unended(oldest)}]}
  end

  # How a call that never said it ended did end is not known, and it is not running.
  defp unended(call), do: call |> history() |> Map.delete("status")

  @doc "The plan as it stands now. Each one the program sends is whole."
  @spec plan(t(), map()) :: {:ok, t(), [change()]} | :error
  def plan(records, %{"entries" => entries}) when is_list(entries),
    do: one(records, %{"type" => "plan", "entries" => entries})

  def plan(_records, _said), do: :error

  @doc "A place in the session that could not be read."
  @spec gap(t()) :: {:ok, t(), [change()]}
  def gap(records), do: one(records, %{"type" => "gap"})

  defp one(records, record),
    do: {:ok, %{records | at: records.at + 1}, [{:ended, Map.put(record, "at", records.at)}]}

  @doc "Nothing more comes: what was still open ends as it stands, in the order it began."
  @spec close(t()) :: {t(), [change()]}
  def close(records) do
    {left, message} = ended(records)
    calls = for {_key, call} <- records.calls, do: {:ended, unended(call)}
    {%{left | calls: %{}}, Enum.sort_by(message ++ calls, fn {:ended, r} -> r["at"] end)}
  end

  @doc "Whether any call was made: one that is open, or one that ended."
  @spec called?(t()) :: boolean()
  def called?(%{calls: calls, ended: ended}), do: calls != %{} or MapSet.size(ended) > 0

  @doc "The words of the agent's open message. Nil where it has none, or none is open."
  @spec words(t()) :: String.t() | nil
  def words(%{message: %{"role" => "agent", "text" => text}}) when text != "", do: text
  def words(%{message: _none}), do: nil

  defp ended(%{message: nil} = records), do: {records, []}

  defp ended(%{message: message} = records) do
    empty? = message["text"] == "" and message["pictures"] == 0
    {%{records | message: nil}, if(empty?, do: [], else: [{:ended, message}])}
  end

  defp identified(record, nil), do: record
  defp identified(record, id), do: Map.put(record, "id", id)

  @doc """
  The ID an item has for the program's `id`: the same, or a digest of one longer than an
  item takes. Nil where the program gave none.
  """
  @spec id(term()) :: String.t() | nil
  def id(id) when is_binary(id) and byte_size(id) in 1..@id_bytes, do: id

  def id(id) when is_binary(id) and id != "",
    do: Base.url_encode64(:crypto.hash(:sha256, id), padding: false)

  def id(_none), do: nil
end
