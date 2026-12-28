defmodule FermixCoding.Claude.RecordCalls do
  @moduledoc """
  The calls in a Claude Code session's own record: which of them a request is
  for, whether a terminal made it, and what a line that comes later says became of
  one.

  A request to approve a call says the tool and its input, and neither an ID of the
  call nor whether a terminal is there to ask at, so the record gives both. Anthropic
  documents none of these lines. What is read is only what they were seen to say
  (`test/fixtures/README.md`), and a line, or a word in one, that this module does not
  know says nothing.
  """

  @typedoc """
  What a line says of a call.

  `:started`: it began to run, after something had asked about it. That line was seen
  for a call that can change something: a command, an edit, a connected server's tool.
  Of one that only reads, such as a page to fetch or a server's tool that says it only
  reads, the record says nothing before its result, however long it runs.

  The others are what the call's result says. `{:allowed, by}`: it was let run by a
  `:hook`, or by `:another`, which is anyone else: the person at the terminal's
  question, their settings, or one this module does not know. `:declined`: the person
  said No to it, or left its question with Esc, which the record does not tell apart.
  `:denied`: a hook refused it. `:refused`: someone else did, such as a rule in the
  settings. `:stopped_before_run` and `:stopped_during_run`: the person stopped the
  session. The second is all the record says of a call that only reads and had begun.
  `:ended`: none of these, so only that the call is over.
  """
  @type said ::
          :started
          | {:allowed, :hook | :another}
          | :declined
          | :denied
          | :refused
          | :stopped_before_run
          | :stopped_during_run
          | :ended

  @doc """
  The ID of the call that a request for `tool` with `input` is for: the one with
  both that has no result yet. `:none` when there is none, and `:several` when there
  are two, since what became of one could be read as the other's. `rows` are the newest
  of the session's record, in the record's order. A helper's calls are not among them:
  its rows are the helper's own.

  `:none` is the usual answer at first, and the caller reads the record again: a
  request comes before Claude Code has written the call's line, by about a tenth of a
  second where it was seen. That line can even come after the one that settles the
  call (`declined-call`), and where it comes together with the result, the answer
  stays `:none`.

  The inputs are compared as values, since their keys come in different orders, and
  only the `input` of the call's own block is read. The record also has what the model
  sent, in `wireToolInputs` beside that block and in `api-request-blob` lines. That
  lacks what Claude Code adds, such as `replace_all` of an Edit, and a request has it.
  """
  @spec call_of([map()], String.t(), map()) :: {:ok, String.t()} | :none | :several
  def call_of(rows, tool, input) when is_list(rows) and is_binary(tool) and is_map(input) do
    ended = Enum.flat_map(rows, &results/1)
    called = rows |> Enum.flat_map(&calls(&1, tool, input)) |> Enum.uniq()

    case called -- ended do
      [id] -> {:ok, id}
      [] -> :none
      [_, _ | _] -> :several
    end
  end

  @doc """
  Whether Claude Code made the call `id` in a terminal, by the word that the call's own
  line has for where it ran: `cli`. Any other word is no terminal, `sdk-cli` of a
  `claude -p` for one, and so is none at all. No other line answers for the call, since
  a run with no terminal can go on with a session that a terminal began. A helper's call
  is none of the session's, as in `call_of/3`.
  """
  @spec made_in_terminal?([map()], String.t()) :: boolean()
  def made_in_terminal?(rows, id) when is_list(rows) and is_binary(id) do
    case for row <- rows, id in made(row), do: row["entrypoint"] do
      [] -> false
      words -> Enum.all?(words, &(&1 == "cli"))
    end
  end

  @doc "What `row` says of the call `id`, and nil when it says nothing of it."
  @spec said_of(map(), String.t()) :: said() | nil
  def said_of(%{"type" => "call-started", "toolUseId" => id}, id) when is_binary(id), do: :started

  def said_of(row, id) when is_map(row) and is_binary(id),
    do: if(id in results(row), do: result(row))

  defp calls(%{"isSidechain" => true}, _tool, _input), do: []

  defp calls(%{"type" => "assistant"} = row, tool, input) do
    for %{"type" => "tool_use", "id" => id, "name" => ^tool, "input" => ^input} <- blocks(row),
        is_binary(id),
        do: id
  end

  defp calls(_row, _tool, _input), do: []

  # The calls that a line makes, whatever their tool.
  defp made(%{"isSidechain" => true}), do: []

  defp made(%{"type" => "assistant"} = row),
    do: for(%{"type" => "tool_use", "id" => id} <- blocks(row), do: id)

  defp made(_row), do: []

  # The calls whose results a line holds.
  defp results(%{"type" => "user"} = row),
    do: for(%{"type" => "tool_result", "tool_use_id" => id} <- blocks(row), do: id)

  defp results(_row), do: []

  defp blocks(%{"message" => %{"content" => blocks}}) when is_list(blocks), do: blocks
  defp blocks(_row), do: []

  # In the order `FermixCoding.Items` reads the same marks in, so that history says
  # `declined` of a call where this does. A stop and a No have one kind,
  # `user-rejected`, which is not read: a stop says when it came, and a No that a
  # person gave it, or in an older record that the owner refused, with no reason. A
  # rule in their settings refuses in their name too, with its reason.
  defp result(%{"toolCallEnded" => "refused"}), do: :declined

  defp result(%{"permissionDecision" => %{"decision" => "reject"} = decision}),
    do: refused(decision["source"], decision["reasonType"])

  defp result(%{"toolCallEnded" => "stopped_before_run"}), do: :stopped_before_run
  defp result(%{"toolCallEnded" => "stopped_during_run"}), do: :stopped_during_run
  defp result(%{"toolDenialByPerson" => true}), do: :declined

  defp result(%{"permissionDecision" => %{"decision" => "accept"} = decision}),
    do: {:allowed, if(decision["source"] == "hook", do: :hook, else: :another)}

  defp result(_row), do: :ended

  defp refused("user_reject", nil), do: :declined
  defp refused("hook", _reason), do: :denied
  defp refused(_source, _reason), do: :refused
end
