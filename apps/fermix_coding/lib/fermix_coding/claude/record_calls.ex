defmodule FermixCoding.Claude.RecordCalls do
  @moduledoc """
  The calls in a Claude Code session's own record: which of them a request is
  for, and what a line that comes later says became of one.

  A request to approve a call says the tool and its input and no ID of the call,
  so the record gives that. Anthropic documents none of these lines. What is read
  is only what they were seen to say (`test/fixtures/README.md`), and a line, or
  a word in one, that this module does not know says nothing.
  """

  # Who let a call run, or refused it, in Claude Code's words.
  @deciders %{"user_temporary" => :person, "hook" => :hook, "config" => :settings}
  @stops ~w(stopped_before_run stopped_during_run)

  @typedoc """
  What a line says of a call.

  `:started`: it began to run, after something had asked about it. `:declined`:
  the person said No to it, or left its question with Esc, which the record does
  not tell apart. `:denied`: a hook refused it. `:stopped`: the person stopped the
  session, before the call ran or while it did. `{:ended, by}`: the call has its
  result, and `by` is who let it run or refused it, nil where the line names no
  one this module knows.
  """
  @type said ::
          :started
          | :declined
          | :denied
          | :stopped
          | {:ended, :person | :hook | :settings | nil}

  @doc """
  The ID of the call that a request for `tool` with `input` is for: the one with
  both that has no result yet. `:none` when there is none, and when there are two,
  since what became of one could be read as the other's. `rows` are the newest of
  the session's record, in the record's order. A helper's calls are not among them:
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
  @spec call_of([map()], String.t(), map()) :: {:ok, String.t()} | :none
  def call_of(rows, tool, input) when is_list(rows) and is_binary(tool) and is_map(input) do
    ended = Enum.flat_map(rows, &results/1)
    called = rows |> Enum.flat_map(&calls(&1, tool, input)) |> Enum.uniq()

    case called -- ended do
      [id] -> {:ok, id}
      _none_or_several -> :none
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

  defp result(%{"permissionDecision" => %{"decision" => "reject"} = decision} = row),
    do: refused(decision["source"], decision["reasonType"], row["toolDenialKind"])

  defp result(%{"toolCallEnded" => ended}) when ended in @stops, do: :stopped
  defp result(%{"toolDenialByPerson" => true}), do: :declined

  defp result(%{"permissionDecision" => %{"source" => source}}),
    do: {:ended, @deciders[source]}

  defp result(_row), do: {:ended, nil}

  defp refused("user_reject", nil, _kind), do: :declined
  defp refused("hook", _reason, "permission-rule"), do: :denied
  defp refused(source, _reason, _kind), do: {:ended, @deciders[source]}
end
