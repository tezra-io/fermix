defmodule FermixCoding.ClaudeRecordCallsTest do
  use ExUnit.Case, async: true
  alias FermixCoding.Claude.RecordCalls
  alias FermixCoding.Items

  # One line for each case, named by the ID of the call it is about
  # (`fixtures/README.md`).
  @record Path.expand("fixtures/claude_record_calls.jsonl", __DIR__)
  @external_resource @record
  @rows @record |> File.stream!() |> Enum.map(&Jason.decode!/1)

  @call "toolu_01Call000000000000000001"
  @edit "toolu_01Edit000000000000000001"
  @declined "toolu_01DeclinedInTerminal0001"
  @input %{
    "command" => "python3 count_pears.py --row 12",
    "description" => "Count the pears in row 12"
  }

  # What each result of the fixture says of its call.
  @said %{
    "toolu_01AllowedInTerminal00001" => {:ended, :person},
    "toolu_01AllowedByHook000000000" => {:ended, :hook},
    "toolu_01AllowedByRule000000000" => {:ended, :settings},
    "toolu_01DeniedByHook0000000000" => :denied,
    @declined => :declined,
    "toolu_01DeclinedInOlderRecord1" => :declined,
    "toolu_01StoppedBeforeRun000001" => :stopped,
    "toolu_01StoppedDuringRun000001" => :stopped,
    "toolu_01RefusedInFermix0000001" => :declined,
    "toolu_01OnlyBeforeRun000000000" => {:ended, nil}
  }

  describe "the call a request is for" do
    test "is the open one of the same tool with the same input" do
      others = [
        call("other-tool", "Write", @input),
        call("other-input", "Bash", %{@input | "command" => "python3 count_pears.py --row 13"}),
        call("less-input", "Bash", Map.delete(@input, "description"))
      ]

      for rows <- [[line(@call) | others], others ++ [line(@call)]],
          do: assert(RecordCalls.call_of(rows, "Bash", @input) == {:ok, @call})
    end

    test "is no call that has its result, whatever came of it" do
      again = call("again", "Bash", @input)

      for {id, _said} <- @said do
        before = call(id, "Bash", @input)
        assert RecordCalls.call_of([before, line(id)], "Bash", @input) == :none
        assert RecordCalls.call_of([before, line(id), again], "Bash", @input) == {:ok, "again"}
        assert RecordCalls.call_of([before, again, line(id)], "Bash", @input) == {:ok, "again"}
      end
    end

    test "is none when two are open, and one again once one of them has its result" do
      rows = [call(@declined, "Bash", @input), call("twin", "Bash", @input)]
      assert RecordCalls.call_of(rows, "Bash", @input) == :none
      assert RecordCalls.call_of(rows ++ [line(@declined)], "Bash", @input) == {:ok, "twin"}
    end

    # Claude Code adds `replace_all` to an Edit, and a request has it. What the model
    # sent is in the record too, beside the call and in a line of its own.
    test "is found by the input it runs with, not by the one the model sent" do
      rows = [line(@edit), sent(@edit)]
      %{@edit => sent} = line(@edit)["wireToolInputs"]
      asked = Map.put(sent, "replace_all", false)
      assert RecordCalls.call_of(rows, "Edit", asked) == {:ok, @edit}
      assert RecordCalls.call_of(rows, "Edit", sent) == :none
    end

    # The line that settles a call was seen before the call's own.
    test "is none until its own line is there, and when its result came with that" do
      settled = [declined_call()]
      assert RecordCalls.call_of(settled, "Bash", @input) == :none

      made = settled ++ [call(@declined, "Bash", @input)]
      assert RecordCalls.call_of(made, "Bash", @input) == {:ok, @declined}

      for rows <- [made ++ [line(@declined)], [line(@declined) | made]],
          do: assert(RecordCalls.call_of(rows, "Bash", @input) == :none)
    end

    test "is one of several in a message, and one call when its line is there twice" do
      both = put_in(line(@call), ["message", "content"], blocks(["a", "b"]))
      assert RecordCalls.call_of([both], "Bash", @input) == :none

      done = put_in(line(@declined), ["message", "content"], [result("a")])
      assert RecordCalls.call_of([both, done], "Bash", @input) == {:ok, "b"}
      assert RecordCalls.call_of([line(@call), line(@call)], "Bash", @input) == {:ok, @call}
    end

    test "is none of a helper's, and none where the record has no such line" do
      helper = Map.put(line(@call), "isSidechain", true)
      asked = %{line(@call) | "type" => "user"}

      for rows <- [[], [helper], [asked], [line(@declined)], [declined_call()], odd()],
          do: assert(RecordCalls.call_of(rows, "Bash", @input) == :none, inspect(rows))
    end
  end

  describe "what a line says of a call" do
    test "it began to run" do
      assert RecordCalls.said_of(started(), @call) == :started
      assert RecordCalls.said_of(started(), @declined) == nil
    end

    test "each result, by what came of the call and who decided it" do
      for {id, said} <- @said do
        assert RecordCalls.said_of(line(id), id) == said, id
        assert RecordCalls.said_of(line(id), @call) == nil, id
      end
    end

    test "a stop is not the person's No, and a mark that is neither names no one" do
      declined = line(@declined)
      stopped = Map.put(declined, "toolCallEnded", "stopped_before_run")
      assert RecordCalls.said_of(Map.delete(stopped, "toolDenialByPerson"), @declined) == :stopped

      for other <- [nil, false, "true"] do
        unsaid = Map.put(declined, "toolDenialByPerson", other)
        assert RecordCalls.said_of(unsaid, @declined) == {:ended, nil}
      end
    end

    # The kind says only that it did not run. Older marks of a No are the owner named
    # as who refused, with no reason beside it, and the word a call ended by.
    test "a No is told by the person's mark, or by an older one" do
      for kind <- [nil, "orchard", "permission-rule"] do
        unkind = Map.put(line(@declined), "toolDenialKind", kind)
        assert RecordCalls.said_of(unkind, @declined) == :declined, inspect(kind)
      end

      older = "toolu_01DeclinedInOlderRecord1"
      by_rule = put_in(line(older), ["permissionDecision", "reasonType"], "rule")
      assert RecordCalls.said_of(by_rule, older) == {:ended, nil}

      refused = "toolu_01RefusedInFermix0000001"
      unmarked = Map.delete(line(refused), "toolDenialByPerson")
      assert RecordCalls.said_of(unmarked, refused) == :declined
    end

    # A Yes for longer than once, or an end this code does not know, is still the
    # call's result.
    test "a result whose decider is not known says only that the call has it" do
      id = "toolu_01AllowedInTerminal00001"
      by = &Map.put(line(id), "permissionDecision", &1)

      for decision <- [
            %{"decision" => "accept", "source" => "orchard"},
            %{"decision" => "accept"},
            %{"source" => 7},
            "accept",
            nil
          ],
          do: assert(RecordCalls.said_of(by.(decision), id) == {:ended, nil}, inspect(decision))

      odd = Map.merge(line(id), %{"toolCallEnded" => "orchard", "toolDenialKind" => "orchard"})
      assert RecordCalls.said_of(odd, id) == {:ended, :person}
    end

    test "a hook's deny is told by who refused, and a rule's refusal is no hook's" do
      id = "toolu_01DeniedByHook0000000000"
      by_rule = put_in(line(id), ["permissionDecision", "source"], "config")
      assert RecordCalls.said_of(by_rule, id) == {:ended, :settings}
    end

    test "nothing: a line this code does not read" do
      assert RecordCalls.said_of(declined_call(), @declined) == nil
      assert RecordCalls.said_of(line(@call), @call) == nil

      # What Claude Code sent the model next has the result again, without a mark.
      assert RecordCalls.said_of(sent(@declined), @declined) == nil

      interrupted = Enum.find(@rows, &(&1["rowSource"] == "harness"))
      for row <- [interrupted | odd()], do: assert(RecordCalls.said_of(row, @call) == nil)

      renamed = %{started() | "type" => "call-orchard"}
      assert RecordCalls.said_of(renamed, @call) == nil
    end

    # The words are Claude Code's to change, and so are the marks beside those
    # that are read.
    test "the same without its words and the marks that are not read" do
      read = ~w(type message toolCallEnded toolDenialKind toolDenialByPerson permissionDecision)
      decided = ~w(decision source reasonType)

      for {id, said} <- @said do
        bare = line(id) |> Map.take(read) |> put_in(["message", "content"], [result(id)])

        bare =
          if is_map(bare["permissionDecision"]),
            do: update_in(bare["permissionDecision"], &Map.take(&1, decided)),
            else: bare

        assert RecordCalls.said_of(bare, id) == said, id
      end
    end
  end

  # What a card is settled by, and what history says of the step, are read from the
  # same marks by two readers, for whatever of them stand on one line.
  test "history says declined of the same results, and stopped where this does" do
    by = &%{"decision" => "reject", "source" => &1, "reasonType" => &2}

    refusals =
      [nil, by.("user_reject", nil), by.("user_reject", "rule"), by.("hook", "hook")] ++
        [by.("config", "rule")]

    for refusal <- refusals,
        ended <- [nil, "refused", "stopped_before_run", "stopped_during_run", "orchard"],
        kind <- [nil, "user-rejected", "permission-rule"],
        person <- [nil, true] do
      marks = %{
        "permissionDecision" => refusal,
        "toolCallEnded" => ended,
        "toolDenialKind" => kind,
        "toolDenialByPerson" => person
      }

      row = Map.merge(line(@declined), marks)
      assert [%{kind: "tool_result", status: status}] = Items.claude(row, :phone)
      said = RecordCalls.said_of(row, @declined)
      assert {marks, said == :declined} == {marks, status == "declined"}
      if said == :stopped, do: assert(status == "stopped", inspect(marks))
      if said == :denied, do: assert(status == "failed", inspect(marks))
    end
  end

  # The message that makes the call, or that holds its result.
  defp line(id), do: Enum.find(@rows, &(&1["type"] in ~w(assistant user) and id in ids(&1)))
  defp started, do: Enum.find(@rows, &(&1["type"] == "call-started"))
  defp declined_call, do: Enum.find(@rows, &(&1["type"] == "declined-call"))

  # What was sent to the model about the call.
  defp sent(id), do: Enum.find(@rows, &(&1["type"] == "api-request-blob" and id in ids(&1)))

  defp ids(%{"message" => %{"content" => blocks}}),
    do: Enum.map(blocks, &(&1["id"] || &1["tool_use_id"]))

  defp call(id, tool, input) do
    block = %{"type" => "tool_use", "id" => id, "name" => tool, "input" => input}
    put_in(line(@call), ["message", "content"], [block])
  end

  defp blocks(ids),
    do:
      for(id <- ids, do: %{"type" => "tool_use", "id" => id, "name" => "Bash", "input" => @input})

  defp result(id), do: %{"type" => "tool_result", "tool_use_id" => id}

  # Lines no record had.
  defp odd do
    [
      %{},
      %{"type" => "orchard", "toolUseId" => @call},
      %{"type" => "call-started"},
      %{"type" => "assistant", "message" => nil},
      %{"type" => "assistant", "message" => %{"content" => "Counting."}},
      %{"type" => "user", "message" => %{"content" => "Count the pears"}},
      %{"type" => "user", "message" => %{"content" => [nil, "Count", %{"type" => 7}]}},
      %{
        "type" => "assistant",
        "message" => %{
          "content" => [%{"type" => "tool_use", "id" => 7, "name" => "Bash", "input" => @input}]
        }
      }
    ]
  end
end
