defmodule FermixCoding.Items do
  @moduledoc """
  Positive projection of native items. This is used for history and live
  activity before assigning any device-visible cursor. Neither raw reasoning
  nor opaque vendor metadata can pass through as an unknown item.
  """
  alias FermixCoding.AttachedFiles
  alias FermixCoding.Calls
  alias FermixCoding.Checklist
  alias FermixCoding.Codex

  @max_bytes 8_192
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

  def codex(%{"type" => "agentMessage", "text" => text}, _, _), do: text_item("reply", text)

  def codex(%{"type" => "userMessage", "content" => blocks}, audience, place)
      when is_list(blocks),
      do: owner(blocks, audience, place[:copies])

  def codex(%{"type" => "reasoning", "summary" => summary}, :desktop, _)
      when is_list(summary),
      do: Enum.flat_map(summary, &text_item("summary", &1))

  def codex(%{"type" => "plan", "text" => text}, _, _), do: text_item("plan", text)

  def codex(%{"type" => "commandExecution"} = item, audience, place) do
    step = described(status(%{kind: "command"}, item["status"]), item, audience, place)

    if audience == :desktop and is_binary(item["command"]),
      do: [Map.put(step, :command, limit(Codex.shown_command(item["command"]), 2048))],
      else: [step]
  end

  def codex(%{"type" => "fileChange", "changes" => changes} = item, audience, place)
      when is_list(changes) do
    step = status(%{kind: "files", count: length(changes)}, item["status"])
    [described(step, item, audience, place)]
  end

  # A helper's start and its end are two items under one ID, named for the
  # helper and never for its thread.
  def codex(%{"type" => "subAgentActivity"} = item, audience, place) do
    case Codex.activity(item) do
      {:started, _, fields} -> [described(helper(fields), item, audience, place)]
      {:ended, _, fields} -> [helper(fields)]
      nil -> []
    end
  end

  def codex(%{"type" => name} = item, audience, place) when name in @tool_items do
    step = status(%{kind: "tool", name: name}, item["status"])
    [described(step, item, audience, place)]
  end

  def codex(%{"type" => "contextCompaction"}, _, _), do: [%{kind: "compaction"}]
  def codex(_unknown, _audience, _place), do: []

  @doc """
  Every item a native row gives carries an ID, so a tail on the session
  repeats the one its history gives: a call keeps its own, any other Claude
  item a digest of its task, row and place in the row, and a Codex item the
  ID Codex gave it, numbered after the first when one item gives several.
  """
  @spec identified([map()], map(), map()) :: [map()]
  def identified(items, %{agent: "claude", task_id: task}, %{"uuid" => row})
      when is_list(items) and is_binary(task) and is_binary(row) do
    for {item, n} <- Enum.with_index(items),
        do:
          Map.put_new_lazy(item, :item_id, fn ->
            digest(%{task: task, row: row, part: n})
          end)
  end

  def identified(items, %{agent: "codex"}, %{"id" => id})
      when is_list(items) and is_binary(id) and byte_size(id) in 1..120 do
    for {item, n} <- Enum.with_index(items),
        do: Map.put_new(item, :item_id, if(n == 0, do: id, else: "#{id}:#{n}"))
  end

  def identified(items, task, row) when is_list(items) and is_map(task) and is_map(row), do: items

  @spec claude(map(), :phone | :desktop, map()) :: [map()]
  def claude(row, audience, place \\ %{})

  def claude(%{"type" => "assistant", "isApiErrorMessage" => true}, _, _),
    do: [%{kind: "warning", status: "failed"}]

  # Claude Code writes a background helper's report to the agent in the
  # owner's voice, though nobody typed it: a user row once the turn has
  # ended, or a queued attachment while it runs. Only its end is shown.
  def claude(
        %{"origin" => %{"kind" => "task-notification"}, "message" => %{"content" => text}} = row,
        _,
        _
      ),
      do: reported(text, row)

  def claude(%{"origin" => %{"kind" => "task-notification"}}, _, _), do: []

  def claude(
        %{
          "type" => "attachment",
          "attachment" => %{
            "type" => "queued_command",
            "origin" => %{"kind" => "task-notification"},
            "prompt" => text
          }
        } = row,
        _,
        _
      ),
      do: reported(text, row)

  # A helper's call answers when its helper ends, or at once with
  # `async_launched` when it runs in the background and reports later.
  def claude(
        %{
          "type" => "user",
          "toolUseResult" => %{"agentId" => _} = answer,
          "message" => %{"content" => [%{"type" => "tool_result", "tool_use_id" => id} = result]}
        } = row,
        _,
        _
      ),
      do: if(row["isSidechain"] == true, do: [], else: answered(id, result, answer, row))

  def claude(%{"type" => role, "message" => %{"content" => body}} = row, audience, place)
      when role in ["user", "assistant"] do
    if row["isMeta"] == true or row["isSidechain"] == true or synthetic?(row),
      do: [],
      else: content(body, role, audience, Map.put(place, :at, time(row["timestamp"])))
  end

  def claude(%{"type" => "system", "subtype" => "compact_boundary"}, _, _),
    do: [%{kind: "compaction"}]

  def claude(_, _, _), do: []

  defp content(body, "assistant", audience, place), do: parts(body, "reply", audience, place)

  defp content(body, "user", audience, place) when is_list(body),
    do: owner(Enum.reject(body, &interrupt?/1), audience, place[:copies])

  defp content(body, "user", audience, place),
    do: if(interrupt?(body), do: [], else: owner([body], audience, place[:copies]))

  # The owner's words, then the files the message carried as chips on its
  # last words: each picture by kind, since the agent keeps no name for it,
  # then each file named in the block Fermix added after the words.
  defp owner(blocks, audience, copies) do
    pictures = for block <- blocks, picture?(block), do: %{kind: "picture"}
    {items, files} = Enum.flat_map_reduce(blocks, [], &said(&1, &2, audience, copies))
    chips(items, pictures ++ files)
  end

  defp said(text, files, _, copies) when is_binary(text), do: words(text, files, copies)
  defp said(%{"type" => "text", "text" => text}, files, _, copies), do: words(text, files, copies)
  defp said(block, files, audience, _), do: {block(block, "user", audience, %{}), files}

  defp words(text, files, copies) do
    {shown, named} = AttachedFiles.detach(text, copies)
    {text_item("user", shown), files ++ Enum.map(named, &%{kind: "file", name: &1})}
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

  defp parts(body, kind, audience, place) when is_list(body),
    do: Enum.flat_map(body, &block(&1, kind, audience, place))

  defp parts(body, kind, _, _), do: text_item(kind, body)

  defp block(%{"type" => "text", "text" => text}, kind, _, _), do: text_item(kind, text)

  # A helper is a subagent item from its call, whose result or report ends
  # it under the call's ID.
  defp block(%{"type" => "tool_use", "name" => name} = use, _, audience, place)
       when name in @helper_calls do
    input = if is_map(use["input"]), do: use["input"], else: %{}
    step = Map.merge(%{kind: "subagent"}, role(input["subagent_type"]))
    started = if is_integer(place[:at]), do: Map.put(step, :started_at, place[:at]), else: step
    [started |> call(use["id"]) |> said_as(Calls.claude(name, input, place[:dir]), audience)]
  end

  defp block(%{"type" => "tool_use", "name" => name} = use, _, audience, place)
       when is_binary(name) do
    kind =
      case name do
        "Bash" -> "command"
        tool when tool in ["Write", "Edit", "MultiEdit", "NotebookEdit"] -> "files"
        _ -> "tool"
      end

    words = Calls.claude(name, use["input"], place[:dir])
    step = %{kind: kind, name: limit(name, 128)}
    item = step |> call(use["id"]) |> said_as(words, audience)
    shown = if audience == :desktop, do: Map.merge(item, facts(name, use["input"])), else: item
    [shown | checklist(name, use["input"])]
  end

  defp block(%{"type" => "tool_result"} = block, _, _, _) do
    status = if block["is_error"] == true, do: "failed", else: "completed"
    [call(%{kind: "tool_result", status: status}, block["tool_use_id"])]
  end

  defp block(_, _, _, _), do: []

  defp answered(id, result, answer, row) do
    status = if result["is_error"] == true, do: "failed", else: "completed"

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

  defp ended(id, status, calls, row) do
    %{kind: "subagent", status: status}
    |> call(id)
    |> Map.merge(%{calls: calls, ended_at: time(row["timestamp"])})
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

  defp described(step, item, audience, place),
    do: said_as(step, Calls.codex(item, place[:dir]), audience)

  # Every app counts a call by its category and server. Only the desktop
  # reads what it ran, so only the desktop gets its words.
  defp said_as(step, words, audience) do
    shown = if audience == :desktop, do: words, else: Map.delete(words, "summary")
    Map.merge(step, Map.new(shown, fn {key, value} -> {field(key), value} end))
  end

  defp field("category"), do: :category
  defp field("summary"), do: :summary
  defp field("server"), do: :server

  # Calls made in one message answer in any order. A result names its call
  # as the live view's item_id does, so a client can pair the two.
  defp call(item, id) when is_binary(id) and byte_size(id) in 1..128,
    do: Map.put(item, :item_id, id)

  defp call(item, _), do: item

  # The desktop reads what a step ran or changed, as Codex's command carries.
  defp facts("Bash", %{"command" => command}) when is_binary(command),
    do: %{command: limit(command, 2048)}

  defp facts("NotebookEdit", input), do: file(input, "notebook_path")

  defp facts(name, input) when name in ["Write", "Edit", "MultiEdit"],
    do: file(input, "file_path")

  defp facts(_, _), do: %{}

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
    item = %{kind: kind, text: limit(text, @max_bytes)}
    if byte_size(text) > @max_bytes, do: [Map.put(item, :truncated, true)], else: [item]
  end

  defp text_item(_, _), do: []

  defp limit(value, max) when byte_size(value) <= max, do: value

  defp limit(value, max) do
    prefix = binary_part(value, 0, max)

    case :unicode.characters_to_binary(prefix) do
      text when is_binary(text) -> :binary.copy(text)
      {:incomplete, valid, _} -> :binary.copy(valid)
      {:error, valid, _} -> :binary.copy(valid)
    end
  end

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
