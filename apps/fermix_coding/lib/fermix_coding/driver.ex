defmodule FermixCoding.Driver do
  @moduledoc """
  Typed duplex driver inside the execution VM. A driver can send a native
  JSON message to its own child or publish a normalized event. No executable,
  path or provider method comes from the control stream.

  A driver also reads what its harness recorded (`c:items/3`, `c:step/2`), and only it
  does: the engine asks it for a session's history, a tail and one record, so what an
  item of a turn was while it ran is what history gives.
  """
  alias FermixCoding.Change
  alias FermixCoding.Wire

  @typedoc """
  A native message to the child, an event for the engine, or a control the
  session hands back to the driver after `ms`: a pure driver's only clock.

  The event that ends a turn the program ended is a `result`, with its `outcome`
  (`completed`, `interrupted` or `failed`). It can also say:

    * `idle`, true where nothing of the session is left running, so that it can stay loaded.
    * `unmetered`, true where the turn's last words used no model, by the program's own count
      and never by what they say: the program said them itself. The engine then asks what is
      left of the owner's plan before it takes the turn for done.
    * `unread`, the names of what the program said that the driver does not know.
  """
  @type action :: {:write, map()} | {:event, map()} | {:after, pos_integer(), map()}
  @typedoc """
  The words a refused provider frame ends a turn on (`refused/2`): the CLI
  did not confirm the model or permissions asked (`incompatible`), opened
  another session than the one asked for (`binding_mismatch`), or did what
  no turn here expects (`unexpected_turn`).
  """
  @type refusal :: :incompatible | :binding_mismatch | :unexpected_turn
  @refusals [:incompatible, :binding_mismatch, :unexpected_turn]
  # An owner types several during one long step, and another session's message
  # can wait among them.
  @steers 8
  # Larger than any note a harness sends on the owner's plan, and within the one chunk that a
  # session at rest is read by (`Session`).
  @usage_note_bytes 8_192
  # As many commands as the engine keeps of a folder (`FermixCore.Coding.Executor.Commands`),
  # and a line with several times what a program was seen to list. Four of them, one for the
  # opening and one for each choice that is set, stay within what a turn may have waiting.
  @listed 500
  @listed_bytes 262_144
  # The most characters of a saved rule a label shows, "…" included.
  @rule_shown 80
  @typedoc """
  Why a turn ends on the driver's word: a failure word, or a refusal with
  which check failed and what arrived in which stage (`refused/2`).
  """
  @type error :: atom() | {refusal(), String.t()}
  @typedoc """
  A new state and its actions, or an error that ends the turn: a provider
  frame the driver cannot read, or a control it cannot take. A control the
  provider merely no longer takes is not an error (`rejected/2`).
  """
  @type reply :: {:ok, map(), [action()]} | {:error, error()}
  @callback new(map()) :: map()
  @callback native(map(), map()) :: reply()
  @callback control(map(), map()) :: reply()
  @doc """
  The largest picture the provider takes inline, `:infinity` where it names no largest, or nil
  when it takes a picture's path.
  """
  @callback inline_picture_bytes() :: pos_integer() | :infinity | nil
  @doc """
  What a native line too long to read shows: a gap (`gap/0`), or nothing where
  the driver knows whose line it was.
  """
  @callback oversized(map()) :: reply()
  @doc """
  What the driver still had to say of the turn when its CLI ended or is made
  to: events alone, no writes.
  """
  @callback exited(map()) :: reply()

  @typedoc """
  A step that ended: the ID its item has, all it printed, nil where that is no text or
  no page shows it, and the files it changed.
  """
  @type step :: %{id: String.t(), output: String.t() | nil, changes: [Change.t()]}

  @doc """
  What does one record of a session show? `record` is one of the harness's own, in the
  form its history keeps it, and the items are made of the parts in `FermixCoding.Items`.
  Each has an ID made from its record alone, so the live view, history and a tail give it
  the same one, and has what the apps' contract asks of its kind (`coding_live_item` in
  `priv/companion/coding.schema.json`), such as a call's `category` (`FermixCoding.Calls`):
  no app reads an item without it. `place` says what is known of where the session runs:
  its folder (`dir`), from which a call names its files, and the folder Fermix copies a
  message's files into (`copies`).
  """
  @callback items(record :: map(), audience :: :phone | :desktop, place :: map()) :: [map()]

  @doc "What did the step that ends with this record do, nil for a record that ends none?"
  @callback step(record :: map(), dir :: String.t() | nil) :: step() | nil

  @doc """
  Does this driver also ask its program for its sessions, or for one's history, with no
  turn? Left out where the program's own files say it, as they do for most. Such a read is
  a launch of the mode `account`, and one that names any other driver is refused.
  """
  @callback reads?() :: boolean()
  @optional_callbacks reads?: 0

  @spec token() :: String.t()
  def token, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  @spec uuid() :: String.t()
  def uuid do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)

    <<one::binary-size(8), two::binary-size(4), three::binary-size(4), four::binary-size(4),
      five::binary>> =
      Base.encode16(<<a::48, 4::4, b::12, 2::2, c::62>>, case: :lower)

    Enum.join([one, two, three, four, five], "-")
  end

  @doc """
  Project a terminal provider error, with the provider's own words for it
  when it gave any, without losing earlier events decoded in the same packet.
  """
  @spec failed(map(), atom(), term()) :: reply()
  def failed(state, code, words \\ nil) when is_map(state) and is_atom(code),
    do: {:ok, %{state | stage: :done}, [{:event, Wire.failure(code, words)}]}

  @doc """
  A provider frame the driver cannot take, ending the turn on the refusal
  whose sentence is true for the check it failed, and naming that check
  and what arrived in which stage, in Fermix's own short words and never
  the frame's message. The detail reaches only the engine's log
  (`Wire.failure/3`).
  """
  @spec refused(refusal(), String.t()) :: {:error, {refusal(), String.t()}}
  def refused(code, detail) when code in @refusals and is_binary(detail) and detail != "",
    do: {:error, {code, detail}}

  @doc "A value the provider reported, as a refusal names it: at most 64 characters, or `none`."
  @spec named(term()) :: String.t()
  def named(value) when is_binary(value) and value != "", do: String.slice(value, 0, 64)
  def named(_value), do: "none"

  @doc """
  A control the provider no longer takes, such as an answer racing the
  request's withdrawal. The engine hears why, and the turn runs on.
  """
  @spec rejected(map(), String.t()) :: reply()
  def rejected(state, control) when is_map(state) and is_binary(control),
    do: {:ok, state, [{:event, Wire.rejection(control)}]}

  @doc """
  The same of one control among several of its kind, by the `ref` the engine gave it, with the
  provider's own `words` for it when it gave any (`Wire.rejection/3`).
  """
  @spec rejected(map(), String.t(), String.t(), term()) :: reply()
  def rejected(state, control, ref, words \\ nil)
      when is_map(state) and is_binary(control) and is_binary(ref),
      do: {:ok, state, [{:event, Wire.rejection(control, ref, words)}]}

  @doc "A control the provider took, which the engine waits on (`Wire.acceptance/2`)."
  @spec accepted(map(), String.t(), String.t()) :: reply()
  def accepted(state, control, ref)
      when is_map(state) and is_binary(control) and is_binary(ref),
      do: {:ok, state, [{:event, Wire.acceptance(control, ref)}]}

  @doc "A steer the provider holds and has yet to read (`Wire.queued/2`)."
  @spec queued(map(), String.t(), String.t()) :: reply()
  def queued(state, "steer", ref) when is_map(state) and is_binary(ref),
    do: {:ok, state, [{:event, Wire.queued("steer", ref)}]}

  @doc "The most steers one turn holds that its agent has yet to read."
  @spec steers() :: pos_integer()
  def steers, do: @steers

  @doc """
  What a harness said unasked of the owner's plan, passed to the engine as the harness wrote
  it: the harness's own reader in the engine knows its words, and nothing here does. One that is
  longer than any such note is dropped.
  """
  @spec usage_note(map()) :: [action()]
  def usage_note(note) when is_map(note) do
    if byte_size(Jason.encode!(note)) <= @usage_note_bytes,
      do: [{:event, %{"type" => "usage_note", "note" => note}}],
      else: []
  end

  @doc """
  That the commands and skills its program lists in the folder may be others now, which it says
  unasked, and often with nothing new. The engine asks for the list itself, of the folder, once an
  app reads it (`FermixCore.Coding.Executor.Commands`).
  """
  @spec commands_changed() :: action()
  def commands_changed, do: {:event, %{"type" => "commands_changed"}}

  @doc """
  The same, with the list as it is now, where the program says that too and has no way to be
  asked for it. Each entry has its `name` and its `description`, in the program's order. One
  with no text for either is left out, and so is one that no longer fits the line this goes to
  the engine in. What an entry is, and how it is run, is the harness's to say there
  (`c:FermixCore.Coding.Harness.commands_said/1`).
  """
  @spec commands_changed([term()]) :: action()
  def commands_changed(listed) when is_list(listed) do
    entries =
      for %{"name" => name, "description" => text} <- listed,
          is_binary(name) and is_binary(text),
          do: %{"name" => name, "description" => text}

    fitting = entries |> Enum.take(@listed) |> fitting()
    {:event, %{"type" => "commands_changed", "listed" => fitting}}
  end

  # One long entry costs those behind it nothing. Each but the first has a comma before it.
  defp fitting(entries) do
    around = byte_size(Jason.encode!(%{"type" => "commands_changed", "listed" => []}))

    {fitting, _room} =
      Enum.flat_map_reduce(entries, @listed_bytes - around + 1, fn entry, room ->
        room_after = room - byte_size(Jason.encode!(entry)) - 1
        if room_after >= 0, do: {[entry], room_after}, else: {[], room}
      end)

    fitting
  end

  @doc """
  The turn goes on with other permissions than it was launched with, as the owner chose on a
  card: all that now holds, as `bound` has it. The session keeps them.
  """
  @spec permitted(map()) :: action()
  def permitted(effective) when is_map(effective),
    do: {:event, %{"type" => "permitted", "effective" => effective}}

  @doc """
  What the owner said on a card, where the harness takes it as their next message. The live
  view shows it as that.
  """
  @spec said(String.t()) :: action()
  def said(text) when is_binary(text), do: {:event, %{"type" => "said", "text" => text}}

  @doc """
  The steps, by their items' IDs, that left something running which can be stopped by itself
  while the turn goes on: all of them, each time one joins them or ends.
  """
  @spec stoppable([String.t()]) :: action()
  def stoppable(steps) when is_list(steps),
    do: {:event, %{"type" => "stoppable", "item_ids" => steps}}

  @doc """
  The goal that the session works toward by itself, as every app is told it, nil where it has
  none: each time the program says something else of it.
  """
  @spec goal(map() | nil) :: action()
  def goal(goal) when is_map(goal) or is_nil(goal),
    do: {:event, %{"type" => "goal", "goal" => goal}}

  @doc """
  A gap: an item like any other, kept by its kind and ID. The line it stands
  for was never read, so its ID is its own: history names the same place by
  where it lies in the transcript, which the stream cannot know.
  """
  @spec gap() :: action()
  def gap, do: item("gap", %{"reason" => "item_too_large", "item_id" => token()})

  @spec http_error(term()) :: atom()
  def http_error(401), do: :signed_out
  def http_error(403), do: :forbidden
  def http_error(429), do: :rate_limited
  def http_error(status) when status in [502, 503, 529], do: :provider_busy
  def http_error(_status), do: :native_error

  @spec item(String.t(), map()) :: action()
  def item(kind, fields) when is_binary(kind) and is_map(fields),
    do: {:event, Map.merge(fields, %{"type" => "item", "kind" => kind})}

  @doc "An item of the one projection (`FermixCoding.Items`), with atom keys, as an event."
  @spec projected(map()) :: action()
  def projected(%{kind: kind} = item) when is_binary(kind) do
    fields = Map.new(Map.delete(item, :kind), fn {key, value} -> {Atom.to_string(key), value} end)
    item(kind, fields)
  end

  @doc """
  A path as a card shows it. One inside the session's folder `dir` is
  written from it, the folder itself as `.`; any other stays absolute, one
  under the owner's `home` written from `~`. Paths compare as text with
  `.` and `..` resolved and no trailing slash: the folder is the physical
  one the engine resolved, so the file system is never asked. A path
  already written from `~` is shown as written. Only a card shows this:
  what goes back to the CLI keeps the path it gave.
  """
  @spec shown_path(String.t(), String.t(), String.t() | nil) :: String.t()
  def shown_path("~" <> _ = path, "/" <> _, _home), do: path

  def shown_path(path, "/" <> _ = dir, home)
      when is_binary(path) and (is_nil(home) or (is_binary(home) and home != "")) do
    full = Path.expand(path, dir)

    case from(full, Path.expand(dir)) do
      {:inside, shown} -> shown
      :outside -> homed(full, home)
    end
  end

  defp homed(full, nil), do: full

  defp homed(full, home) do
    case from(full, Path.expand(home, "/")) do
      {:inside, "."} -> "~"
      {:inside, rest} -> "~/" <> rest
      :outside -> full
    end
  end

  # `full` from `folder`, both expanded: the folder itself is `.`.
  defp from(folder, folder), do: {:inside, "."}

  defp from(full, folder) do
    below = if folder == "/", do: "/", else: folder <> "/"

    if String.starts_with?(full, below),
      do: {:inside, String.replace_prefix(full, below, "")},
      else: :outside
  end

  @doc """
  A rule on one line for the label of the choice that saves it, ending in
  `rest` when whole and cut when long: the choice's own step shows all of it.
  """
  @spec rule_words(String.t(), String.t()) :: String.t()
  def rule_words(rule, rest) when is_binary(rule) and is_binary(rest) do
    line = String.replace(rule, ~r/[\s\p{Cc}]+/u, " ")

    if String.length(line) <= @rule_shown,
      do: line <> rest,
      else: String.slice(line, 0, @rule_shown - 1) <> "…"
  end

  @doc """
  A card for a live request, and the handle its answer is read by. `info`
  names the item of the step the request gates (`item_id`), the ID the
  step's item carries in the live view and history, or nil when it names
  none. Each of its `choices` is its kind, its label and what its answer stands
  for. A rule to save has what the owner is shown of it behind these, and a
  choice that takes the owner's words on why has `:reason` there.
  """
  @spec question(String.t(), map(), map(), list()) :: {map(), map()}
  def question(kind, %{item_id: item} = info, actions, fields)
      when is_binary(kind) and (is_nil(item) or is_binary(item)) and is_map(actions) and
             is_list(fields) do
    ref = token()

    {options, replies} =
      Enum.map_reduce(info.choices, %{}, &choice/2)

    card = %{
      "type" => "decision",
      "kind" => kind,
      "ref" => ref,
      "item_id" => item,
      "choices" => options,
      "detail" => info.detail,
      "title" => info.title,
      "fields" => fields
    }

    {card, replies} = bounded(card, replies)
    {card, Map.merge(actions, %{ref: ref, replies: replies, answered: false})}
  end

  # Keep native data out of the primary if the complete request
  # cannot fit an app frame. A negative answer still selects the
  # provider's exact response, or the unsupported request ends the turn.
  defp bounded(card, replies) do
    if byte_size(Jason.encode!(card)) > 32_768 do
      choices = Enum.filter(card["choices"], &(&1["kind"] in ~w(deny cancel)))
      proof = Base.url_encode64(:crypto.hash(:sha256, Jason.encode!(card)), padding: false)

      view =
        Map.merge(card, %{
          "blocked_reason" => "action_too_large",
          "native_digest" => proof,
          "choices" => choices,
          "title" => "Action too large to display",
          "detail" => "",
          "fields" => []
        })

      {view, Map.take(replies, Enum.map(choices, & &1["id"]))}
    else
      {card, replies}
    end
  end

  # A saved rule also carries the native update its answer relays, which
  # the engine reads to know what the vendor will write, never to answer.
  defp choice({"save_rule", label, action, rule}, map) do
    {entry, replies} = choice({"save_rule", label, action}, map)
    {Map.merge(entry, %{"rule" => rule, "update" => action}), replies}
  end

  defp choice({key, label, action, :reason}, map) do
    {entry, replies} = choice({key, label, action}, map)
    {Map.put(entry, "reason", true), replies}
  end

  defp choice({key, label, action}, map) do
    id = token()
    {%{"kind" => key, "label" => label, "id" => id}, Map.put(map, id, action)}
  end
end
