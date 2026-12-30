defmodule FermixCoding.Items do
  @moduledoc """
  The one projection of native items. The live drivers, history and the tail
  all call it, so an item followed live is the item history gives: the same
  kind, the same ID and the same fields. Neither raw reasoning nor opaque
  vendor metadata can pass through as an unknown item. It shapes what the
  desktop reads; `phone/1` takes from that what a phone reads.
  """
  alias FermixCoding.AttachedFiles
  alias FermixCoding.Calls
  alias FermixCoding.Change
  alias FermixCoding.Checklist
  alias FermixCoding.Claude
  alias FermixCoding.Claude.PeerMessage
  alias FermixCoding.Codex
  alias FermixCoding.OwnerWords
  alias FermixCoding.SessionMessage
  alias FermixCoding.Text
  alias FermixCoding.Wire

  # A message is shown whole. Its text is bounded only so that one item always
  # fits one Code line: by its own size, and by the size JSON gives it, which
  # writes a control character as six bytes.
  @text_bytes 262_144
  @json_bytes 600_000
  # The two around a text's JSON.
  @quotes 2
  @tool_items ~w(mcpToolCall dynamicToolCall collabAgentToolCall webSearch imageView imageGeneration)
  @helper_calls ~w(Agent Task)
  @interrupts ["[Request interrupted by user]", "[Request interrupted by user for tool use]"]
  @report_head ~r/\A<task-notification>\s*<task-id>a[0-9a-f]{16}<\/task-id>\s*<tool-use-id>([A-Za-z0-9_-]{1,128})<\/tool-use-id>\s*(?:<output-file>[^<]*<\/output-file>\s*)?<status>([a-z]{1,16})<\/status>/
  @report_tail ~r/(?:<usage>((?:(?!<\/?usage>).)*)<\/usage>\s*)?<\/task-notification>\s*\z/s
  @reported %{
    "completed" => "completed",
    "failed" => "failed",
    "killed" => "stopped",
    "stopped" => "stopped"
  }
  # Claude Code's words for a call that a stop ended, or its own end cut off:
  # by how the call ended or, where that is not said, by its kind.
  @stopped ~w(stopped_before_run stopped_during_run task_stopped)
  @stopped_kinds ~w(user-rejected interrupted cancelled)
  # A command cut off by Claude Code's own end has no such mark, only this
  # sentence of Claude Code's as the last line of its result.
  @cut_off "This command was cut off: it was killed while Claude Code was shutting down"
  @phone_hidden ~w(summary usage)
  @phone_dropped ~w(summary command files)
  @helper_fields %{
    "item_id" => :item_id,
    "role" => :role,
    "started_at" => :started_at,
    "status" => :status,
    "ended_at" => :ended_at
  }

  @doc """
  `place` names the session folder (`dir`), from which a call names its
  files, and the folder Fermix copies a message's files into (`copies`),
  when they are known: only a block naming copies there is Fermix's own
  and taken out.
  """
  @spec codex(map(), :phone | :desktop, map()) :: [map()]
  def codex(item, audience, place \\ %{})
      when is_map(item) and audience in [:phone, :desktop] and is_map(place),
      do: item |> codex_items(place) |> codex_ids(item) |> shown(audience)

  defp codex_items(%{"type" => "agentMessage", "text" => text}, _), do: text_item("reply", text)

  defp codex_items(%{"type" => "userMessage", "content" => blocks}, place) when is_list(blocks),
    do: owner(blocks, place)

  defp codex_items(%{"type" => "reasoning", "summary" => summary}, _) when is_list(summary),
    do: Enum.flat_map(summary, &text_item("summary", &1))

  defp codex_items(%{"type" => "plan", "text" => text}, _), do: text_item("plan", text)

  defp codex_items(%{"type" => "commandExecution"} = item, place) do
    step = described(status(%{kind: "command"}, Codex.ended(item)), item, place)

    if is_binary(item["command"]),
      do: [Map.put(step, :command, Text.cut(Codex.shown_command(item["command"]), 2048))],
      else: [step]
  end

  defp codex_items(%{"type" => "fileChange", "changes" => changes} = item, place)
       when is_list(changes) do
    names =
      for %{"path" => path} <- Enum.take(changes, 32), is_binary(path), do: Path.basename(path)

    step = status(%{kind: "files", count: length(changes)}, item["status"])
    step = if names == [], do: step, else: Map.put(step, :files, names)
    [step |> described(item, place) |> changed(Change.codex(item, place[:dir]))]
  end

  # A helper's start and its end are two items under one ID, named for the
  # helper and never for its thread.
  defp codex_items(%{"type" => "subAgentActivity"} = item, place) do
    case Codex.activity(item) do
      {:started, _, fields} -> [described(helper(fields), item, place)]
      {:ended, _, fields} -> [helper(fields)]
      nil -> []
    end
  end

  defp codex_items(%{"type" => name} = item, place) when name in @tool_items do
    step = status(%{kind: "tool", name: name}, item["status"])
    [described(step, item, place)]
  end

  defp codex_items(%{"type" => "contextCompaction"}, _), do: [%{kind: "compaction"}]
  defp codex_items(_unknown, _place), do: []

  # Every item carries an ID computed from its record alone, so the live
  # view, history and a tail give it the same one: a call keeps its own, a
  # Codex item the ID Codex gave it, numbered after the first when one item
  # gives several, and any other Claude item a digest of its row and its
  # place in the row.
  defp codex_ids(items, %{"id" => id}) when is_binary(id) and byte_size(id) in 1..120 do
    for {item, n} <- Enum.with_index(items),
        do: Map.put_new(item, :item_id, if(n == 0, do: id, else: "#{id}:#{n}"))
  end

  defp codex_ids(items, _), do: items

  defp claude_ids(items, %{"uuid" => row}) when is_binary(row) do
    for {item, n} <- Enum.with_index(items),
        do: Map.put_new_lazy(item, :item_id, fn -> digest(%{row: row, part: n}) end)
  end

  defp claude_ids(items, _), do: items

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

  defp shown(items, :desktop), do: items
  defp shown(items, :phone), do: Enum.flat_map(items, &phone/1)

  @doc """
  The row Claude Code writes to its transcript for a frame it streams: the
  stream names a few keys its own way, tells how a step ended in a list
  beside its result, and marks an API error by the error rather than by
  `isApiErrorMessage`. A frame without a time takes `now`.
  """
  @spec claude_row(map(), DateTime.t()) :: map()
  def claude_row(frame, %DateTime{} = now) when is_map(frame) do
    renamed =
      for {from, to} <- [{"session_id", "sessionId"}, {"tool_use_result", "toolUseResult"}],
          is_map_key(frame, from),
          into: %{},
          do: {to, frame[from]}

    error? =
      frame["type"] == "assistant" and
        (frame["error"] != nil or is_integer(frame["api_error_status"]))

    frame
    |> Map.drop(["session_id", "tool_use_result", "tool_result_meta"])
    |> Map.merge(renamed)
    |> Map.merge(said_of_step(frame["tool_result_meta"]))
    |> Map.put_new("timestamp", DateTime.to_iso8601(now))
    |> then(&if(error?, do: Map.put(&1, "isApiErrorMessage", true), else: &1))
  end

  # Claude Code gives a step's result a message of its own.
  defp said_of_step([%{} = said]) do
    decision = said["permission_decision"]

    %{
      "toolDenialKind" => said["non_execution_kind"],
      "toolCallEnded" => said["call_ended"],
      "permissionDecision" =>
        if(is_map(decision), do: Map.put(decision, "reasonType", decision["reason_type"]))
    }
  end

  defp said_of_step(_), do: %{}

  @doc """
  The end of a Claude helper that Claude Code reports by its call's ID, in
  Claude Code's own status word, as its transcript later says it.
  """
  @spec helper_ended(String.t(), term(), term(), DateTime.t()) :: [map()]
  def helper_ended(use, status, calls, %DateTime{} = at) when is_binary(use) do
    case Map.fetch(@reported, status) do
      {:ok, shown} ->
        [ended(use, shown, if(is_integer(calls), do: calls), DateTime.to_iso8601(at))]

      :error ->
        []
    end
  end

  @spec claude(map(), :phone | :desktop, map()) :: [map()]
  def claude(row, audience, place \\ %{})
      when is_map(row) and audience in [:phone, :desktop] and is_map(place),
      do: row |> claude_items(place) |> claude_ids(row) |> shown(audience)

  # An API error shows as a warning, never as a reply: the type is Fermix's,
  # from Claude Code's own tag by the rule a turn ends by
  # (`FermixCoding.Claude.failure/1`); the words are the vendor's, one bounded
  # line (`FermixCoding.Wire.vendor_message/1`).
  defp claude_items(%{"type" => "assistant", "isApiErrorMessage" => true} = row, _),
    do: [api_error(row)]

  # Claude Code writes a background helper's report to the agent in the
  # owner's voice, though nobody typed it: a user row once the turn has
  # ended, or a queued attachment while it runs. Only its end is shown.
  defp claude_items(
         %{"origin" => %{"kind" => "task-notification"}, "message" => %{"content" => text}} = row,
         _
       ),
       do: reported(text, row)

  defp claude_items(%{"origin" => %{"kind" => "task-notification"}}, _), do: []

  defp claude_items(
         %{
           "type" => "attachment",
           "attachment" => %{
             "type" => "queued_command",
             "origin" => %{"kind" => "task-notification"},
             "prompt" => text
           }
         } = row,
         _
       ),
       do: reported(text, row)

  # What the agent read while it worked: another session's message, or the
  # owner's own, typed as the turn ran. One Claude Code queued for itself is
  # no message. The stream names another session's by the message's own ID,
  # which this row keeps beside its own.
  defp claude_items(%{"isSidechain" => true, "type" => "attachment"}, _), do: []

  defp claude_items(
         %{
           "type" => "attachment",
           "attachment" =>
             %{"type" => "queued_command", "origin" => %{"kind" => "peer"} = origin} = read
         },
         _
       ),
       do: origin |> carried() |> claude_ids(%{"uuid" => read["source_uuid"]})

  defp claude_items(
         %{"type" => "attachment", "attachment" => %{"type" => "queued_command"} = read} = row,
         place
       ) do
    if typed_midway?(read),
      do: content(read["prompt"], "user", of_row(row, place)),
      else: []
  end

  # Another Claude Code session's message that started a turn. Claude Code
  # marks it as its own record, and keeps the words beside the ones it wrote
  # for the agent.
  defp claude_items(%{"type" => "user", "origin" => %{"kind" => "peer"} = origin} = row, _),
    do: if(row["isSidechain"] == true, do: [], else: carried(origin))

  # A helper's call answers when its helper ends, or at once with
  # `async_launched` when it runs in the background and reports later.
  defp claude_items(
         %{
           "type" => "user",
           "toolUseResult" => %{"agentId" => _} = answer,
           "message" => %{"content" => [%{"type" => "tool_result", "tool_use_id" => id} = result]}
         } = row,
         _
       ),
       do: if(row["isSidechain"] == true, do: [], else: answered(id, result, answer, row))

  # Claude Code writes the summary a compaction carries forward in the
  # owner's voice; the compaction item stands for it, so it is never shown.
  defp claude_items(%{"type" => role, "message" => %{"content" => body}} = row, place)
       when role in ["user", "assistant"] do
    if row["isMeta"] == true or row["isSidechain"] == true or row["isCompactSummary"] == true or
         synthetic?(row),
       do: [],
       else: content(body, role, of_row(row, place))
  end

  defp claude_items(%{"type" => "system", "subtype" => "compact_boundary"}, _),
    do: [%{kind: "compaction"}]

  defp claude_items(_, _), do: []

  defp typed_midway?(%{"isMeta" => true}), do: false
  defp typed_midway?(%{"origin" => %{"kind" => kind}}), do: kind == "human"
  defp typed_midway?(read), do: read["commandMode"] == "prompt"

  defp carried(origin) do
    case PeerMessage.read(origin) do
      {:ok, message} -> [sent(message)]
      :error -> []
    end
  end

  # What a row says of every block in it.
  defp of_row(row, place) do
    said = %{at: time(row["timestamp"]), unfinished: unfinished(row)}
    place |> Map.merge(said) |> Map.put(:change, Change.claude(row, place[:dir]))
  end

  defp api_error(row) do
    failure =
      case Claude.failure(row) do
        {:decided, code} when is_atom(code) and not is_nil(code) -> Atom.to_string(code)
        _untyped -> nil
      end

    %{kind: "warning", status: "failed", failure: failure}
    |> Map.put(:vendor_message, Wire.vendor_message(Claude.said(row)))
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp content(body, "assistant", place), do: parts(body, "reply", place)

  defp content(body, "user", place),
    do: body |> List.wrap() |> Enum.map(&typed/1) |> Enum.reject(&is_nil/1) |> owner(place)

  # The message's words, then the files it carried as chips on its
  # last words: each picture by kind, since the agent keeps no name for it,
  # then each file named in the block Fermix added after the words.
  defp owner(blocks, place) do
    pictures = for block <- blocks, picture?(block), do: %{kind: "picture"}
    {items, files} = Enum.flat_map_reduce(blocks, [], &said(&1, &2, place))
    chips(items, pictures ++ files)
  end

  defp said(text, files, place) when is_binary(text), do: words(text, files, place[:copies])

  defp said(%{"type" => "text", "text" => text}, files, place),
    do: words(text, files, place[:copies])

  defp said(block, files, place), do: {block(block, "user", place), files}

  defp words(text, files, copies) do
    {shown, named} = AttachedFiles.detach(text, copies)
    {asked(shown), files ++ Enum.map(named, &%{kind: "file", name: &1})}
  end

  # What the agent was asked: the owner's words, or another session's with who
  # sent them. What Fermix wrote around those is the agent's, and never shown.
  defp asked(text) do
    case SessionMessage.read(text) do
      {:ok, message} -> [sent(message)]
      :error -> text_item("user", text)
    end
  end

  defp sent(%{from: from, text: text}) do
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

  defp parts(body, kind, place) when is_list(body),
    do: Enum.flat_map(body, &block(&1, kind, place))

  defp parts(body, kind, _), do: text_item(kind, body)

  defp block(%{"type" => "text", "text" => text}, kind, _), do: text_item(kind, text)

  # A helper is a subagent item from its call, whose result or report ends
  # it under the call's ID.
  defp block(%{"type" => "tool_use", "name" => name} = use, _, place)
       when name in @helper_calls do
    input = if is_map(use["input"]), do: use["input"], else: %{}
    step = Map.merge(%{kind: "subagent"}, role(input["subagent_type"]))
    started = if is_integer(place[:at]), do: Map.put(step, :started_at, place[:at]), else: step
    [started |> call(use["id"]) |> said_as(Calls.claude(name, input, place[:dir]))]
  end

  defp block(%{"type" => "tool_use", "name" => name} = use, _, place) when is_binary(name) do
    kind =
      case name do
        "Bash" -> "command"
        tool when tool in ["Write", "Edit", "MultiEdit", "NotebookEdit"] -> "files"
        _ -> "tool"
      end

    words = Calls.claude(name, use["input"], place[:dir])
    step = %{kind: kind, name: Text.cut(name, 128)}
    item = step |> call(use["id"]) |> said_as(words) |> Map.merge(facts(name, use["input"]))
    [item | checklist(name, use["input"])]
  end

  defp block(%{"type" => "tool_result"} = block, _, %{unfinished: word, change: files}) do
    status = if block["is_error"] == true, do: word, else: "completed"
    step = call(%{kind: "tool_result", status: status}, block["tool_use_id"])
    [changed(step, files)]
  end

  defp block(_, _, _), do: []

  # Why a step's result is an error, from what Claude Code records of it, and
  # from its words only where they are all it records (`@cut_off`). The owner
  # declined it when their answer said so (`FermixCoding.Claude.Approvals`);
  # one declined in a terminal says that a person denied it or, in an older
  # record, names them as who decided and gives no reason. A rule in their own
  # settings names them too, with its reason: a rule, a hook or auto mode that
  # refused the step made it fail.
  defp unfinished(%{"toolCallEnded" => "refused"}), do: "declined"

  defp unfinished(%{"permissionDecision" => %{"decision" => "reject"} = decision}) do
    if decision["source"] == "user_reject" and is_nil(decision["reasonType"]),
      do: "declined",
      else: "failed"
  end

  defp unfinished(%{"toolCallEnded" => ended}) when ended in @stopped, do: "stopped"
  defp unfinished(%{"toolDenialByPerson" => true}), do: "declined"
  defp unfinished(%{"toolDenialKind" => kind}) when kind in @stopped_kinds, do: "stopped"

  defp unfinished(%{"toolUseResult" => said}) when is_binary(said) do
    last = said |> String.split("\n") |> List.last()
    if String.starts_with?(last, @cut_off), do: "stopped", else: "failed"
  end

  defp unfinished(_), do: "failed"

  defp answered(id, result, answer, row) do
    status = if result["is_error"] == true, do: unfinished(row), else: "completed"

    if answer["status"] == "async_launched",
      do: [],
      else: [
        Map.merge(ended(id, status, answer["totalToolUseCount"], row), role(answer["agentType"]))
      ]
  end

  defp reported(text, row) do
    case report(text) do
      {:ok, %{use: id, status: status, calls: calls}} -> [ended(id, status, calls, row)]
      :none -> []
    end
  end

  defp ended(id, status, calls, %{} = row), do: ended(id, status, calls, row["timestamp"])

  defp ended(id, status, calls, at) do
    %{kind: "subagent", status: status}
    |> call(id)
    |> Map.merge(%{calls: calls, ended_at: time(at)})
    |> Map.reject(fn {_, value} -> is_nil(value) end)
  end

  defp role(type) when is_binary(type) and type != "", do: %{role: String.slice(type, 0, 64)}
  defp role(_), do: %{}

  defp helper(fields) do
    Map.new(fields, fn {key, value} -> {Map.fetch!(@helper_fields, key), value} end)
    |> Map.put(:kind, "subagent")
  end

  defp checklist("TodoWrite", input) do
    case Checklist.claude(input) do
      {:ok, fields} ->
        [
          %{
            kind: "checklist",
            item_id: fields["item_id"],
            steps: fields["steps"],
            count: fields["count"]
          }
        ]

      :none ->
        []
    end
  end

  defp checklist(_, _), do: []

  defp described(step, item, place), do: said_as(step, Calls.codex(item, place[:dir]))

  # Every app counts a call by its category and server. Only the desktop
  # reads what it ran (`phone/1`).
  defp said_as(step, words),
    do: Map.merge(step, Map.new(words, fn {key, value} -> {field(key), value} end))

  defp field("category"), do: :category
  defp field("count"), do: :count
  defp field("summary"), do: :summary
  defp field("server"), do: :server

  # What the step that ends an edit says it changed, live and in history.
  defp changed(step, []), do: step
  defp changed(step, files), do: Map.put(step, :change, Change.shown(files))

  # Calls made in one message answer in any order. A result names its call
  # as the live view's item_id does, so a client can pair the two.
  defp call(item, id) when is_binary(id) and byte_size(id) in 1..128,
    do: Map.put(item, :item_id, id)

  defp call(item, _), do: item

  # The desktop reads what a step ran or changed, as Codex's command
  # carries, and the file any other step names, such as a read.
  defp facts("Bash", %{"command" => command}) when is_binary(command),
    do: %{command: Text.cut(command, 2048)}

  defp facts("NotebookEdit", input), do: file(input, "notebook_path")
  defp facts(_, input), do: file(input, "file_path")

  defp file(input, key) do
    case input do
      %{^key => path} when is_binary(path) -> %{files: [Path.basename(path)], count: 1}
      _ -> %{}
    end
  end

  defp status(step, native) do
    case Codex.step_status(native) do
      nil -> step
      status -> Map.put(step, :status, status)
    end
  end

  defp text_item(kind, text) when is_binary(text) and byte_size(text) > 0 do
    case whole(text) do
      {shown, false} -> [%{kind: kind, text: shown}]
      {shown, true} -> [%{kind: kind, text: shown, truncated: true}]
    end
  end

  defp text_item(_, _), do: []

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

  @doc """
  A part of a message Claude Code records in the owner's voice, with only
  their own words in it: nil when it holds none (`FermixCoding.OwnerWords`).
  """
  @spec typed(term()) :: term() | nil
  def typed(%{"type" => "text", "text" => text} = block) when is_binary(text),
    do: with(words when is_binary(words) <- typed(text), do: %{block | "text" => words})

  def typed(text) when is_binary(text) do
    with false <- interrupt?(text), {_kind, words} <- OwnerWords.read(text) do
      words
    else
      _ -> nil
    end
  end

  def typed(block), do: block

  @doc "Whether a part of a message is a command the owner ran in Claude Code."
  @spec command?(term()) :: boolean()
  def command?(%{"type" => "text", "text" => text}), do: command?(text)
  def command?(text) when is_binary(text), do: match?({:command, _}, OwnerWords.read(text))
  def command?(_block), do: false

  @doc """
  The line Claude Code writes after an interrupt, in the owner's voice
  though nobody typed it: neither a prompt nor a message to show.
  """
  @spec interrupt?(term()) :: boolean()
  def interrupt?(%{"type" => "text", "text" => text}), do: text in @interrupts
  def interrupt?(text) when is_binary(text), do: text in @interrupts
  def interrupt?(_), do: false

  @doc "A reply Claude Code wrote itself, after a stop or for an API error. No model said it."
  @spec synthetic?(term()) :: boolean()
  def synthetic?(%{"type" => "assistant", "message" => %{"model" => "<synthetic>"}}), do: true
  def synthetic?(_), do: false

  # A row's ISO 8601 `timestamp` in Unix seconds, nil when it has none.
  defp time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _} -> DateTime.to_unix(at)
      {:error, _} -> nil
    end
  end

  defp time(_), do: nil

  # A background helper's report, as Claude Code writes it to the session:
  # its task, the call that started it and its status come first, and its
  # usage last, after the helper's own words, which can quote anything. Only
  # an agent's report qualifies; a background command's names a task of
  # another kind.
  defp report(text) when is_binary(text) do
    with [use, status] <- Regex.run(@report_head, text, capture: :all_but_first),
         true <- is_map_key(@reported, status),
         usage when is_list(usage) <- Regex.run(@report_tail, text, capture: :all_but_first) do
      {:ok, %{use: use, status: @reported[status], calls: calls(usage)}}
    else
      _ -> :none
    end
  end

  defp report(_), do: :none

  # A report without its usage still ends the helper, with no count.
  defp calls([usage]) do
    case Regex.run(~r/<tool_uses>(\d{1,9})<\/tool_uses>/, usage, capture: :all_but_first) do
      [n] -> String.to_integer(n)
      nil -> nil
    end
  end

  defp calls([]), do: nil

  defp digest(term) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary(term, [:deterministic]))
    |> Base.url_encode64(padding: false)
  end
end
