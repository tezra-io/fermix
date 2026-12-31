defmodule FermixCoding.Claude.RecordCalls do
  @moduledoc """
  The calls in a Claude Code session's own record: which of them a request is for and
  what became of it, and whether the turn that asks runs in a terminal.

  A request to approve a call says the tool and its input, and neither an ID of the
  call nor whether a terminal is there to ask at, so the record gives both. The second
  is there when the request comes. The first mostly is not: Claude Code was seen to
  write the message that makes a call only once its question was answered. Of a call
  that was let run, that it began comes first, then that message, then the result. Of
  one that was refused, the message and the result come together, and either can be the
  first of the two.

  So a request's call is found while more of the record is read (`t:calls/0`). Anthropic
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

  @typedoc """
  What the record has told so far of the calls that a request for `tool` with `input`
  can be for. `made` are the IDs of those calls, `past` the calls that were decided when
  the record was first read for it (`asked/4`), none of which is its own, and `said` the
  first word on each call since, whether or not its message is there yet.
  """
  @type calls :: %{
          tool: String.t(),
          input: map(),
          past: [String.t()],
          made: [String.t()],
          said: %{String.t() => said()}
        }

  @doc """
  The calls a request of the turn `prompt` for `tool` with `input` can be for, as the
  record stands: those of that turn with both that nothing was said of yet, mostly none. A
  call that began or has its result is one that was decided before it and stays out, also
  where more is said of that later: of two commands in one message Claude Code asks for the
  second once the first is answered, and can write the first one's result after that.

  `rows` are the newest of the record, in its order. The turn is what stands from the row
  that opened it on, the one with its `turnPromptId`, or all of them where none is that
  row, since the turn began before them then. A result names the turn too, by `promptId`
  alone, and does not open it. A call that an earlier turn left open, as a session that was
  killed leaves one, is not the request's.
  """
  @spec asked([map()], String.t(), String.t(), map()) :: calls()
  def asked(rows, prompt, tool, input)
      when is_list(rows) and is_binary(prompt) and is_binary(tool) and is_map(input) do
    none = %{tool: tool, input: input, past: [], made: [], said: %{}}
    past = Map.keys(Enum.reduce(rows, none, &heard/2).said)
    %{none | past: past, made: Enum.reduce(of_turn(rows, prompt), none, &heard/2).made -- past}
  end

  defp of_turn(rows, prompt) do
    case Enum.drop_while(rows, &(&1["turnPromptId"] != prompt)) do
      [] -> rows
      turn -> turn
    end
  end

  @doc """
  The same once `rows`, written since, are read too, in the record's order. They are read
  up to the one that says which call it was and what became of it, or that there is more
  than one it can be: what stands after that changes neither.
  """
  @spec read(calls(), [map()]) :: calls()
  def read(%{made: _, said: _} = calls, rows) when is_list(rows) do
    Enum.reduce_while(rows, calls, fn row, calls ->
      if told?(found(calls)), do: {:halt, calls}, else: {:cont, heard(row, calls)}
    end)
  end

  @doc """
  The request's call, with what was said of it, nil for nothing yet. `:none` while the
  record does not name it, and `:several` where it names two, since what became of one
  could be read as the other's.
  """
  @spec found(calls()) :: {:ok, String.t(), said() | nil} | :none | :several
  def found(%{made: made, said: said}) do
    case made do
      [id] -> {:ok, id, said[id]}
      [] -> :none
      [_, _ | _] -> :several
    end
  end

  defp told?({:ok, _id, said}), do: said != nil
  defp told?(found), do: found == :several

  # The first word on a call counts: that it began comes before its result.
  defp heard(row, calls) do
    made = for id <- made(row, calls), id not in calls.past, do: id
    said = for {id, said} <- said(row), id not in calls.past, into: %{}, do: {id, said}
    %{calls | made: Enum.uniq(calls.made ++ made), said: Map.merge(said, calls.said)}
  end

  @doc """
  Where Claude Code runs the turn `prompt`, the `prompt_id` of a request, by one line of
  the record: the turn's own prompt, or a result in it. `:terminal` where that says `cli`,
  and `:elsewhere` where it has another word, `sdk-cli` of a `claude -p` for one, or none.
  Nil for every other line. One of another turn says nothing of this one, since a run with
  no terminal can go on with a session that a terminal began, nor does a helper's.
  """
  @spec ran_in(map(), String.t()) :: :terminal | :elsewhere | nil
  def ran_in(%{"isSidechain" => true}, prompt) when is_binary(prompt), do: nil

  def ran_in(%{"type" => "user", "promptId" => prompt} = row, prompt) when is_binary(prompt),
    do: if(row["entrypoint"] == "cli", do: :terminal, else: :elsewhere)

  def ran_in(row, prompt) when is_map(row) and is_binary(prompt), do: nil

  # The calls with the request's tool and input that a line names. The inputs are compared
  # as values, since their keys come in different orders. The record also has what the model
  # sent, in `wireToolInputs` beside a call's block and in `api-request-blob` lines, which
  # is not read: it lacks what Claude Code adds, such as `replace_all` of an Edit, and a
  # request has it. A helper's calls are its own.
  defp made(%{"isSidechain" => true}, _calls), do: []

  defp made(%{"type" => "assistant"} = row, %{tool: tool, input: input}) do
    for %{"type" => "tool_use", "id" => id, "name" => ^tool, "input" => ^input} <- blocks(row),
        is_binary(id),
        do: id
  end

  defp made(
         %{"type" => "call-started", "toolUseId" => id, "name" => tool, "input" => input},
         %{tool: tool, input: input}
       )
       when is_binary(id),
       do: [id]

  defp made(_row, _calls), do: []

  # What a line says, of each call it says something of.
  defp said(%{"type" => "call-started", "toolUseId" => id}) when is_binary(id),
    do: [{id, :started}]

  defp said(%{"type" => "user"} = row) do
    for %{"type" => "tool_result", "tool_use_id" => id} <- blocks(row),
        is_binary(id),
        do: {id, result(row)}
  end

  defp said(_row), do: []

  defp blocks(%{"message" => %{"content" => blocks}}) when is_list(blocks), do: blocks
  defp blocks(_row), do: []

  # In the order `FermixCoding.Claude.Items` reads the same marks in, so that history says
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
