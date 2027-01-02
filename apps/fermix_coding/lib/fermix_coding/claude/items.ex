defmodule FermixCoding.Claude.Items do
  @moduledoc """
  What Claude Code's records show: the rows of its transcript, which its stream gives
  in the same form but for a few keys (`row/2`). The live driver, history and the tail
  all read a row here (`FermixCoding.Items`).
  """
  alias FermixCoding.Answers
  alias FermixCoding.Change
  alias FermixCoding.Checklist
  alias FermixCoding.Claude
  alias FermixCoding.Claude.Calls
  alias FermixCoding.Claude.OwnerWords
  alias FermixCoding.Claude.PeerMessage
  alias FermixCoding.Items
  alias FermixCoding.Text
  alias FermixCoding.Wire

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
  # What Claude Code's own screen has before the words a person refuses a step with. An agent
  # that is given the words alone takes them for an error of the step's, and sets them aside.
  @refused "The user doesn't want to proceed with this tool use. The tool use was rejected " <>
             "(eg. if it was a file edit, the new_string was NOT written to the file). " <>
             "To tell you how to proceed, the user said:\n"
  @todo %{"pending" => "pending", "in_progress" => "running", "completed" => "completed"}
  # The stream's name for a key, and the transcript's.
  @renamed %{"session_id" => "sessionId", "tool_use_result" => "toolUseResult"}
  # What is around the words a command of Claude Code's own printed.
  @printed ~w(local-command-stdout local-command-stderr)
  # The codes that paint such words, which are there where a terminal was to show them.
  @paint ~r/\e\[[0-9;:?]*[A-Za-z]/

  @doc """
  The items of one row (`c:FermixCoding.Driver.items/3`). Every item carries an ID
  computed from its row alone: a call keeps its own, and any other item has a digest of
  its row and its place in the row.
  """
  @spec items(map(), :phone | :desktop, map()) :: [map()]
  def items(row, audience, place)
      when is_map(row) and audience in [:phone, :desktop] and is_map(place),
      do: row |> shown(place) |> named(row) |> Items.shown(audience)

  @doc "What the agent is told of a step that its owner refused with `words`, as Claude Code says it."
  @spec refused(String.t()) :: String.t()
  def refused(words) when is_binary(words), do: @refused <> words

  defp named(items, %{"uuid" => row}) when is_binary(row) do
    for {item, n} <- Enum.with_index(items),
        do: Map.put_new_lazy(item, :item_id, fn -> digest(%{row: row, part: n}) end)
  end

  defp named(items, _), do: items

  @doc """
  The row Claude Code writes to its transcript for a frame it streams: the
  stream names a few keys its own way, tells how a step ended in a list
  beside its result, and marks an API error by the error rather than by
  `isApiErrorMessage`. A frame without a time takes `now`.
  """
  @spec row(map(), DateTime.t()) :: map()
  def row(frame, %DateTime{} = now) when is_map(frame) do
    renamed =
      for {from, to} <- @renamed,
          is_map_key(frame, from),
          into: %{},
          do: {to, frame[from]}

    error? =
      frame["type"] == "assistant" and
        (frame["error"] != nil or is_integer(frame["api_error_status"]))

    frame
    |> Map.drop(["tool_result_meta", "isSynthetic" | Map.keys(@renamed)])
    |> Map.merge(renamed)
    |> Map.merge(for_agent(frame))
    |> Map.merge(said_of_step(frame["tool_result_meta"]))
    |> Map.put_new("timestamp", DateTime.to_iso8601(now))
    |> then(&if(error?, do: Map.put(&1, "isApiErrorMessage", true), else: &1))
  end

  # Words that Claude Code gave the agent itself, such as what a skill says.
  defp for_agent(%{"isSynthetic" => true}), do: %{"isMeta" => true}
  defp for_agent(_frame), do: %{}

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

  # An API error shows as a warning, never as a reply: the type is Fermix's,
  # from Claude Code's own tag by the rule a turn ends by
  # (`FermixCoding.Claude.failure/1`); the words are the vendor's, one bounded
  # line (`FermixCoding.Wire.vendor_message/1`).
  defp shown(%{"type" => "assistant", "isApiErrorMessage" => true} = row, _),
    do: [api_error(row)]

  # Claude Code writes a background helper's report to the agent in the
  # owner's voice, though nobody typed it: a user row once the turn has
  # ended, or a queued attachment while it runs. Only its end is shown.
  defp shown(
         %{"origin" => %{"kind" => "task-notification"}, "message" => %{"content" => text}} = row,
         _
       ),
       do: reported(text, row)

  defp shown(%{"origin" => %{"kind" => "task-notification"}}, _), do: []

  defp shown(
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
  defp shown(%{"isSidechain" => true, "type" => "attachment"}, _), do: []

  defp shown(
         %{
           "type" => "attachment",
           "attachment" =>
             %{"type" => "queued_command", "origin" => %{"kind" => "peer"} = origin} = read
         },
         _
       ),
       do: origin |> carried() |> named(%{"uuid" => read["source_uuid"]})

  defp shown(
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
  defp shown(%{"type" => "user", "origin" => %{"kind" => "peer"} = origin} = row, _),
    do: if(row["isSidechain"] == true, do: [], else: carried(origin))

  # What a command that Claude Code runs itself printed: live in a message of no model's, and in
  # the transcript in a row of its own, with the same ID. A compaction's item stands for what
  # `/compact` prints.
  defp shown(%{"type" => "assistant", "local_command_run" => %{"command" => "compact"}}, _),
    do: []

  defp shown(%{"type" => "assistant", "local_command_source" => said}, _), do: printed(said)

  defp shown(%{"type" => "system", "subtype" => "local_command", "content" => said} = row, _),
    do: if(row["isMeta"] == true or row["isSidechain"] == true, do: [], else: printed(said))

  # A helper's call answers when its helper ends, or at once with
  # `async_launched` when it runs in the background and reports later.
  defp shown(
         %{
           "type" => "user",
           "toolUseResult" => %{"agentId" => _} = answer,
           "message" => %{"content" => [%{"type" => "tool_result", "tool_use_id" => id} = result]}
         } = row,
         _
       ),
       do: if(row["isSidechain"] == true, do: [], else: answered(id, result, answer, row))

  # Claude Code writes the summary a compaction carries forward in the
  # owner's voice, and behind it the command that asked for one, typed in a
  # terminal or sent by Fermix. The compaction item stands for both, so
  # neither is ever shown.
  defp shown(%{"type" => role, "message" => %{"content" => body}} = row, place)
       when role in ["user", "assistant"] do
    if row["isMeta"] == true or row["isSidechain"] == true or row["isCompactSummary"] == true or
         synthetic?(row) or (role == "user" and compacts?(body)),
       do: [],
       else: content(body, role, of_row(row, place))
  end

  defp shown(%{"type" => "system", "subtype" => "compact_boundary"}, _),
    do: [%{kind: "compaction"}]

  defp shown(_, _), do: []

  # A text that is not one whole such element is none that a command printed.
  defp printed(said) when is_binary(said) do
    said = String.trim(said)

    Enum.find_value(@printed, [], fn name ->
      {opening, ending} = {"<#{name}>", "</#{name}>"}

      if String.starts_with?(said, opening) and String.ends_with?(said, ending),
        do:
          said
          |> String.replace_prefix(opening, "")
          |> String.replace_suffix(ending, "")
          |> unpainted()
    end)
  end

  defp printed(_said), do: []

  defp unpainted(text) do
    text = Regex.replace(@paint, text, "")
    if String.trim(text) == "", do: [], else: Items.text("reply", text)
  end

  defp compacts?(body), do: body |> List.wrap() |> Enum.any?(&(command(&1) == "/compact"))

  defp typed_midway?(%{"isMeta" => true}), do: false
  defp typed_midway?(%{"origin" => %{"kind" => kind}}), do: kind == "human"
  defp typed_midway?(read), do: read["commandMode"] == "prompt"

  defp carried(origin) do
    case PeerMessage.read(origin) do
      {:ok, message} -> [Items.received(message)]
      :error -> []
    end
  end

  # What a row says of every block in it.
  defp of_row(row, place) do
    said = %{at: time(row["timestamp"]), unfinished: unfinished(row), told: told(row)}
    place |> Map.merge(said) |> Map.put(:change, changes(row, place[:dir]))
  end

  # What the owner answered, which Claude Code keeps beside the result of the
  # step that asked them, the only one in its row.
  defp told(%{
         "toolUseResult" => %{"questions" => questions, "answers" => %{} = answers} = told,
         "message" => %{"content" => [%{"type" => "tool_result"}]}
       })
       when is_list(questions) do
    notes = if is_map(told["annotations"]), do: told["annotations"], else: %{}

    asked =
      for %{"question" => question} when is_binary(question) and question != "" <- questions do
        given = answers[question] |> List.wrap() |> Enum.filter(&is_binary/1)
        %{question: question, answers: given, note: note(notes[question])}
      end

    if asked == [], do: %{}, else: Answers.of(asked)
  end

  defp told(_row), do: %{}

  defp note(%{"notes" => note}) when is_binary(note), do: note
  defp note(_none), do: nil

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

  defp content(body, "user", place) do
    body
    |> List.wrap()
    |> Enum.map(&typed/1)
    |> Enum.reject(&is_nil/1)
    |> Items.owner(place[:copies], &block(&1, "user", place))
  end

  defp parts(body, kind, place) when is_list(body),
    do: Enum.flat_map(body, &block(&1, kind, place))

  defp parts(body, kind, _), do: Items.text(kind, body)

  defp block(%{"type" => "text", "text" => text}, kind, _), do: Items.text(kind, text)

  # A helper is a subagent item from its call, whose result or report ends
  # it under the call's ID.
  defp block(%{"type" => "tool_use", "name" => name} = use, _, place)
       when name in @helper_calls do
    input = if is_map(use["input"]), do: use["input"], else: %{}
    step = Map.merge(%{kind: "subagent"}, role(input["subagent_type"]))
    started = if is_integer(place[:at]), do: Map.put(step, :started_at, place[:at]), else: step
    [started |> call(use["id"]) |> Items.described(Calls.said(name, input, place[:dir]))]
  end

  defp block(%{"type" => "tool_use", "name" => name} = use, _, place) when is_binary(name) do
    kind =
      case name do
        "Bash" -> "command"
        tool when tool in ["Write", "Edit", "MultiEdit", "NotebookEdit"] -> "files"
        _ -> "tool"
      end

    words = Calls.said(name, use["input"], place[:dir])
    step = %{kind: kind, name: Text.cut(name, 128)}

    item =
      step |> call(use["id"]) |> Items.described(words) |> Map.merge(facts(name, use["input"]))

    [item | listed(name, use["input"])]
  end

  # A step that did not end well changed nothing, and nobody answered it. What the owner said
  # as they refused it is a message of theirs.
  defp block(%{"type" => "tool_result", "is_error" => true} = block, _, %{unfinished: word}) do
    words = if word == "declined", do: said_to(block["content"]), else: []
    [call(%{kind: "tool_result", status: word}, block["tool_use_id"]) | words]
  end

  defp block(%{"type" => "tool_result"} = block, _, %{change: files, told: told}) do
    step = call(%{kind: "tool_result", status: "completed"}, block["tool_use_id"])
    [step |> Items.changed(files) |> Map.merge(told)]
  end

  defp block(_, _, _), do: []

  defp said_to(@refused <> words),
    do: if(String.trim(words) == "", do: [], else: Items.text("user", words))

  defp said_to([%{"type" => "text", "text" => text}]), do: said_to(text)
  defp said_to(_told), do: []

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

  defp listed("TodoWrite", input) do
    case checklist(input) do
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

  defp listed(_, _), do: []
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

  @doc "The checklist a TodoWrite call's input holds."
  @spec checklist(term()) :: {:ok, map()} | :none
  def checklist(%{"todos" => todos}) when is_list(todos),
    do: {:ok, Checklist.of(todos, "content", @todo)}

  def checklist(_), do: :none

  @doc """
  What the step that a row ends printed, and the file it changed
  (`c:FermixCoding.Driver.step/2`).
  """
  @spec step(map(), String.t() | nil) :: FermixCoding.Driver.step() | nil
  def step(
        %{"type" => "user", "message" => %{"content" => [%{"tool_use_id" => id} = result]}} = row,
        dir
      )
      when is_binary(id),
      do: %{id: id, output: output(row, result), changes: changes(row, dir)}

  def step(row, _dir) when is_map(row), do: nil

  # What a row that no page shows printed is not given either.
  defp output(row, %{"type" => "tool_result", "content" => text}) when is_binary(text) do
    unless row["isMeta"] == true or row["isSidechain"] == true, do: text
  end

  defp output(_row, _result), do: nil

  @doc "The file a row of Claude Code's changed, `[]` for a row that is no edit's good end."
  @spec changes(map(), String.t() | nil) :: [Change.t()]
  def changes(
        %{
          "toolUseResult" => %{"filePath" => path, "structuredPatch" => patch} = made,
          "message" => %{"content" => [%{"type" => "tool_result"} = result]}
        },
        dir
      )
      when is_binary(path) and path != "" and is_list(patch) do
    cond do
      result["is_error"] == true ->
        []

      made["type"] == "create" ->
        [Change.file("added", path, nil, Change.added(made["content"]), dir)]

      true ->
        [Change.file("modified", path, nil, hunks(patch), dir)]
    end
  end

  def changes(row, _dir) when is_map(row), do: []

  defp hunks(patch) do
    hunks =
      for %{"oldStart" => old, "newStart" => new, "lines" => lines} <- patch,
          is_integer(old) and is_integer(new) and is_list(lines),
          do: %{old: old, new: new, lines: lines}

    if length(hunks) == length(patch), do: hunks
  end

  @doc """
  A part of a message Claude Code records in the owner's voice, with only
  their own words in it: nil when it holds none (`FermixCoding.Claude.OwnerWords`).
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
  def command?(block), do: command(block) != nil

  # The command's name, with no word that came after it.
  defp command(%{"type" => "text", "text" => text}), do: command(text)

  defp command(text) when is_binary(text) do
    with {:command, words} <- OwnerWords.read(text),
         do: words |> String.split(" ", parts: 2) |> hd(),
         else: (_ -> nil)
  end

  defp command(_block), do: nil

  @doc """
  The line Claude Code writes after an interrupt, in the owner's voice
  though nobody typed it: neither a prompt nor a message to show.
  """
  @spec interrupt?(term()) :: boolean()
  def interrupt?(%{"type" => "text", "text" => text}), do: text in @interrupts
  def interrupt?(text) when is_binary(text), do: text in @interrupts
  def interrupt?(_), do: false

  @doc "Whether a transcript's row is what a command that Claude Code ran itself printed."
  @spec printed?(map()) :: boolean()
  def printed?(row) when is_map(row),
    do: match?(%{"type" => "system", "subtype" => "local_command"}, row)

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
