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
  @read "toolu_01ReadAllowedByHook00001"
  @server_read "toolu_01ServerReadByHook000001"
  @server_tool "toolu_01ServerToolByHook000001"
  @fetch "toolu_01WebFetchByHook00000001"
  @stopped "toolu_01StoppedDuringRun000001"
  @question "toolu_01QuestionByHook00000001"
  @plan "toolu_01PlanByHook000000000001"
  @no_terminal "toolu_01NoTerminal000000000001"
  @input %{
    "command" => "python3 count_pears.py --row 12",
    "description" => "Count the pears in row 12"
  }

  # What each result of the fixture says of its call.
  @said %{
    "toolu_01AllowedInTerminal00001" => {:allowed, :another},
    "toolu_01AllowedByHook000000000" => {:allowed, :hook},
    @read => {:allowed, :hook},
    @server_read => {:allowed, :hook},
    @server_tool => {:allowed, :hook},
    @fetch => {:allowed, :hook},
    "toolu_01AllowedByRule000000000" => {:allowed, :another},
    "toolu_01DeniedByHook0000000000" => :denied,
    @question => {:allowed, :hook},
    "toolu_01QuestionInTerminal0001" => {:allowed, :another},
    "toolu_01QuestionDenied00000001" => :denied,
    @plan => {:allowed, :hook},
    "toolu_01PlanDenied000000000001" => :denied,
    @declined => :declined,
    "toolu_01DeclinedInOlderRecord1" => :declined,
    "toolu_01StoppedBeforeRun000001" => :stopped_before_run,
    @stopped => :stopped_during_run,
    "toolu_01RefusedInFermix0000001" => :declined,
    "toolu_01OnlyBeforeRun000000000" => :ended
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
        ended = result_line(id)
        assert RecordCalls.call_of([before, ended], "Bash", @input) == :none
        assert RecordCalls.call_of([before, ended, again], "Bash", @input) == {:ok, "again"}
        assert RecordCalls.call_of([before, again, ended], "Bash", @input) == {:ok, "again"}
      end
    end

    test "is not told from another open one, and is again once that has its result" do
      rows = [call(@declined, "Bash", @input), call("twin", "Bash", @input)]
      assert RecordCalls.call_of(rows, "Bash", @input) == :several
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
      assert RecordCalls.call_of([both], "Bash", @input) == :several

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

  describe "whether a terminal made a call" do
    test "is said by the call's own line, whatever the others say" do
      rows = [line(@call), line(@no_terminal)]
      assert RecordCalls.made_in_terminal?(rows, @call)
      refute RecordCalls.made_in_terminal?(rows, @no_terminal)

      # Such a run's call is its request's like any other.
      input = %{"command" => "python3 count_pears.py --row 14"}
      input = Map.put(input, "description", "Count the pears in row 14")
      assert RecordCalls.call_of(rows, "Bash", input) == {:ok, @no_terminal}
    end

    test "is no with any other word than a terminal's, and with none" do
      for entry <- ["sdk-py", "claude-desktop", "orchard", "CLI", "", nil, true] do
        row = Map.put(line(@call), "entrypoint", entry)
        refute RecordCalls.made_in_terminal?([row], @call), inspect(entry)
      end

      refute RecordCalls.made_in_terminal?([Map.delete(line(@call), "entrypoint")], @call)
    end

    # Each of these but the odd ones is a terminal's, and none is the line that makes the
    # call: a helper's calls are its own.
    test "is no for a helper's call, and where the call's line is not there" do
      helper = Map.put(line(@call), "isSidechain", true)

      for {rows, id} <- [
            {[], @call},
            {[helper], @call},
            {[line(@read), started()], @call},
            {[line(@declined)], @declined},
            {odd(), @call}
          ],
          do: refute(RecordCalls.made_in_terminal?(rows, id), inspect(rows))
    end

    test "is no where the call's line is there twice and one says another thing" do
      assert RecordCalls.made_in_terminal?([line(@call), line(@call)], @call)
      other = %{line(@call) | "entrypoint" => "sdk-cli"}

      for rows <- [[line(@call), other], [other, line(@call)]],
          do: refute(RecordCalls.made_in_terminal?(rows, @call))
    end
  end

  describe "what a line says of a call" do
    test "it began to run" do
      assert RecordCalls.said_of(started(), @call) == :started
      assert RecordCalls.said_of(started(), @declined) == nil
    end

    test "each result, by what came of the call and who decided it" do
      for {id, said} <- @said do
        assert RecordCalls.said_of(result_line(id), id) == said, id
        assert RecordCalls.said_of(result_line(id), @call) == nil, id
      end
    end

    # The record has no line that says such a call began: its result is all it says, so
    # one that was stopped as it ran has no other word that it did.
    test "a call that only reads is its request's, and only its result says of it" do
      page = %{
        "url" => "https://pears.example/rows",
        "prompt" => "How many rows does this page name?"
      }

      for {id, tool, input, said} <- [
            {@read, "Read", %{"file_path" => "/invented/barn/ladders.txt", "limit" => 3},
             {:allowed, :hook}},
            {@server_read, "mcp__orchard__read_rows", %{"row" => 12}, {:allowed, :hook}},
            {@fetch, "WebFetch", page, {:allowed, :hook}},
            {@stopped, "mcp__orchard__read_rows", %{"row" => 13}, :stopped_during_run}
          ] do
        assert RecordCalls.call_of([line(id)], tool, input) == {:ok, id}
        assert said_in_turn(id) == [{"user", said}]
      end
    end

    test "a server's tool that can change something has a line that it began" do
      made = [line(@server_tool)]

      assert RecordCalls.call_of(made, "mcp__orchard__mark_rows", %{"row" => 12}) ==
               {:ok, @server_tool}

      assert said_in_turn(@server_tool) == [
               {"call-started", :started},
               {"user", {:allowed, :hook}}
             ]
    end

    # A plan that is approved begins, as a command does. A question has no such line:
    # its answer is its result. What a request has of a plan is in the call's own block,
    # and not in what the model sent.
    test "a question and a plan are their requests', and say who answered them" do
      rows = [%{"label" => "Row 12", "description" => "By the gate"}]
      rows = rows ++ [%{"label" => "Row 13", "description" => "By the barn"}]
      asked = %{"question" => "Which row is counted first?", "header" => "Row"}
      asked = Map.merge(asked, %{"options" => rows, "multiSelect" => false})
      made = [line(@question)]
      ask = &RecordCalls.call_of(made, "AskUserQuestion", %{"questions" => &1})
      assert ask.([asked]) == {:ok, @question}
      assert ask.([%{asked | "multiSelect" => true}]) == :none
      assert said_in_turn(@question) == [{"user", {:allowed, :hook}}]

      plan = %{
        "plan" =>
          "# Plan: count row 12\n\n1. Read `rows.txt`.\n2. Write the count to `count.txt`.\n",
        "planFilePath" => "/invented/plans/count-the-pears-in-row-twelve.md"
      }

      assert line(@plan)["wireToolInputs"] == %{@plan => %{}}
      assert RecordCalls.call_of([line(@plan)], "ExitPlanMode", plan) == {:ok, @plan}

      assert said_in_turn(@plan) == [
               {"call-started", :started},
               {"user", {:allowed, :hook}}
             ]
    end

    defp said_in_turn(id),
      do: for(row <- @rows, said = RecordCalls.said_of(row, id), do: {row["type"], said})

    test "a stop is not the person's No, and a mark that is neither names no one" do
      declined = line(@declined)

      for how <- ["stopped_before_run", "stopped_during_run"] do
        stopped = Map.put(declined, "toolCallEnded", how)
        assert RecordCalls.said_of(stopped, @declined) == String.to_existing_atom(how)
      end

      for other <- [nil, false, "true"] do
        unsaid = Map.put(declined, "toolDenialByPerson", other)
        assert RecordCalls.said_of(unsaid, @declined) == :ended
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
      assert RecordCalls.said_of(by_rule, older) == :refused

      refused = "toolu_01RefusedInFermix0000001"
      unmarked = Map.delete(line(refused), "toolDenialByPerson")
      assert RecordCalls.said_of(unmarked, refused) == :declined
    end

    # A Yes for longer than once is one, and so is one of a decider yet to come.
    test "a result that says accept was allowed, by a hook or by another than one" do
      id = "toolu_01AllowedInTerminal00001"
      by = &Map.put(line(id), "permissionDecision", &1)

      for source <- ["user_permanent", "orchard", "", nil, 7] do
        accepted = by.(%{"decision" => "accept", "source" => source})
        assert RecordCalls.said_of(accepted, id) == {:allowed, :another}, inspect(source)
      end

      assert RecordCalls.said_of(by.(%{"decision" => "accept"}), id) == {:allowed, :another}

      for marks <- [%{}, %{"toolCallEnded" => "orchard", "toolDenialKind" => "orchard"}] do
        accepted = by.(%{"decision" => "accept", "source" => "hook"}) |> Map.merge(marks)
        assert RecordCalls.said_of(accepted, id) == {:allowed, :hook}
      end
    end

    test "a result that says reject was refused, by a hook, by the person or by neither" do
      id = "toolu_01DeniedByHook0000000000"
      by = &Map.put(line(id), "permissionDecision", &1)

      for reject <- [
            %{"decision" => "reject", "source" => "config", "reasonType" => "rule"},
            %{"decision" => "reject", "source" => "orchard"},
            %{"decision" => "reject"}
          ],
          do: assert(RecordCalls.said_of(by.(reject), id) == :refused, inspect(reject))

      # Who refused is told by the source alone.
      for kind <- [nil, "orchard", "user-rejected"] do
        unkind = Map.put(line(id), "toolDenialKind", kind)
        assert RecordCalls.said_of(unkind, id) == :denied, inspect(kind)
      end
    end

    # None of these was seen on one line: what stopped or declined the call came last.
    test "a stop, or the person's No, is what came of a call that was allowed as well" do
      for source <- ["hook", "user_temporary"],
          {marks, said} <- [
            {%{"toolCallEnded" => "stopped_before_run"}, :stopped_before_run},
            {%{"toolCallEnded" => "stopped_during_run"}, :stopped_during_run},
            {%{"toolDenialByPerson" => true}, :declined}
          ] do
        accepted = %{"permissionDecision" => %{"decision" => "accept", "source" => source}}
        row = @fetch |> result_line() |> Map.merge(accepted) |> Map.merge(marks)
        assert {source, RecordCalls.said_of(row, @fetch)} == {source, said}
      end
    end

    test "a result with no decision this code knows says only that the call has it" do
      id = "toolu_01AllowedInTerminal00001"

      for decision <- [%{"source" => "hook"}, %{"decision" => "orchard"}, "accept", nil] do
        row = Map.put(line(id), "permissionDecision", decision)
        assert RecordCalls.said_of(row, id) == :ended, inspect(decision)
      end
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
        bare = result_line(id) |> Map.take(read) |> put_in(["message", "content"], [result(id)])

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
    by = &%{"decision" => &1, "source" => &2, "reasonType" => &3}

    decisions =
      [nil, by.("reject", "user_reject", nil), by.("reject", "user_reject", "rule")] ++
        [by.("reject", "hook", "hook"), by.("reject", "config", "rule")] ++
        [by.("accept", "hook", "hook"), by.("accept", "user_temporary", nil)]

    for decision <- decisions,
        ended <- [nil, "refused", "stopped_before_run", "stopped_during_run", "orchard"],
        kind <- [nil, "user-rejected", "permission-rule"],
        person <- [nil, true] do
      marks = %{
        "permissionDecision" => decision,
        "toolCallEnded" => ended,
        "toolDenialKind" => kind,
        "toolDenialByPerson" => person
      }

      row = Map.merge(line(@declined), marks)
      assert [%{kind: "tool_result", status: status}] = Items.claude(row, :phone)
      said = RecordCalls.said_of(row, @declined)
      assert {marks, said == :declined} == {marks, status == "declined"}
      stopped? = said in [:stopped_before_run, :stopped_during_run]
      if stopped?, do: assert(status == "stopped", inspect(marks))
      if said == :denied, do: assert(status == "failed", inspect(marks))
    end
  end

  # The first line of a call: the message that makes it, or else its result.
  defp line(id), do: Enum.find(@rows, &(&1["type"] in ~w(assistant user) and id in ids(&1)))
  defp result_line(id), do: Enum.find(@rows, &(&1["type"] == "user" and id in ids(&1)))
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
