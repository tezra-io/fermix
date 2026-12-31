defmodule FermixCoding.ClaudeRecordCallsTest do
  use ExUnit.Case, async: true
  alias FermixCoding.Claude
  alias FermixCoding.Claude.RecordCalls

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
  # The turn that the fixture's first prompt opens, and that of its results.
  @turn "c2b7e4a9-5f13-4d60-9b8e-71a0d6c3f245"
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

  describe "the calls a request can be for, as it comes" do
    # As Claude Code was seen to ask: the message that makes the call is written later.
    test "are none where the record has no line of it" do
      helper = Map.put(line(@call), "isSidechain", true)
      asked = %{line(@call) | "type" => "user"}

      for rows <- [[], [helper], [asked], [line(@declined)], [declined_call()], odd()],
          do: assert(found(rows) == :none, inspect(rows))
    end

    test "are the open ones of the same tool with the same input" do
      others = [
        call("other-tool", "Write", @input),
        call("other-input", "Bash", %{@input | "command" => "python3 count_pears.py --row 13"}),
        call("less-input", "Bash", Map.delete(@input, "description"))
      ]

      for rows <- [[line(@call) | others], others ++ [line(@call)]],
          do: assert(found(rows) == {:ok, @call, nil})

      both = put_in(line(@call), ["message", "content"], blocks(["a", "b"]))
      assert found([both]) == :several
      assert found([line(@call), line(@call)]) == {:ok, @call, nil}
    end

    # Claude Code adds `replace_all` to an Edit, and a request has it. What the model
    # sent is in the record too, beside the call and in a line of its own.
    test "have the input the call runs with, not the one the model sent" do
      rows = [line(@edit), sent(@edit)]
      %{@edit => sent} = line(@edit)["wireToolInputs"]
      asked = Map.put(sent, "replace_all", false)
      assert found(rows, "Edit", asked) == {:ok, @edit, nil}
      assert found(rows, "Edit", sent) == :none
    end

    test "are none that has its result or that began, whatever is said of it later" do
      again = call("again", "Bash", @input)
      began = began("again")

      for {id, _said} <- @said do
        before = call(id, "Bash", @input)
        ended = result_line(id)

        for rows <- [[before, ended], [ended, before], [ended], [began(id)], [began(id), before]] do
          assert found(rows) == :none
          assert found(rows ++ [again]) == {:ok, "again", nil}
          calls = asked(rows, "Bash", @input)
          assert found(RecordCalls.read(calls, [before, began(id), ended])) == :none
          later = RecordCalls.read(calls, [before, ended, again, began])
          assert found(later) == {:ok, "again", :started}
        end
      end
    end

    # A session that was killed as a call ran that only reads has no result of it, and one
    # that goes on with it can ask the same again.
    test "are none that an earlier turn left open" do
      [opens, _] = prompts()
      left = call("left", "Bash", @input)
      assert opens["turnPromptId"] == @turn
      assert found([left, opens]) == :none
      assert found([left, opens, line(@call)]) == {:ok, @call, nil}
      assert found([left, opens, line(@call), result_line(@fetch)]) == {:ok, @call, nil}
      calls = asked([left, opens], "Bash", @input)
      assert found(RecordCalls.read(calls, [began(@call)])) == {:ok, @call, :started}
    end

    # A result with a picture in it leaves the turn's prompt behind what is read, and all
    # of that is the turn's then. A result names the turn too, and does not open it.
    test "are all that are open where the row that opened the turn is not read" do
      [_, other] = prompts()
      ended = result_line(@fetch)
      assert ended["promptId"] == @turn
      refute is_map_key(ended, "turnPromptId")

      for rows <- [[], [ended], [other]], {before, later} <- [{rows, []}, {[], rows}] do
        read = before ++ [line(@call)] ++ later
        assert found(read) == {:ok, @call, nil}
        # One that only reads, or that a hook refused, has no more than its result.
        calls = asked(read, "Bash", @input)

        denied =
          Map.put(result_line("toolu_01DeniedByHook0000000000"), "message", result_of(@call))

        assert found(RecordCalls.read(calls, [denied])) == {:ok, @call, :denied}
      end
    end

    # Its message can be written once the next turn has begun.
    test "are none that was decided before the turn, whatever is said of it later" do
      [typed, _] = prompts()
      calls = asked([began(@call), typed, line(@call)], "Bash", @input)
      assert found(calls) == :none
      again = [result_line(@fetch), call("again", "Bash", @input)]
      assert found(RecordCalls.read(calls, [line(@call) | again])) == {:ok, "again", nil}
    end
  end

  describe "the call of a request, as the record goes on" do
    setup do: %{none: asked([], "Bash", @input)}

    # In the order each was seen: allowed, denied by a hook, and No at the terminal.
    test "is the one that is named next, with the first word on it", %{none: none} do
      allowed = "toolu_01AllowedInTerminal00001"
      denied = "toolu_01DeniedByHook0000000000"
      made = &call(&1, "Bash", @input)

      for {id, rows, said} <- [
            {allowed, [began(allowed), made.(allowed), result_line(allowed)], :started},
            {denied, [made.(denied), result_line(denied)], :denied},
            {@declined, [made.(@declined), declined_call(), line(@declined)], :declined},
            {@declined, [declined_call(), made.(@declined), line(@declined)], :declined}
          ] do
        assert found(RecordCalls.read(none, rows)) == {:ok, id, said}
        # It is the same where the record is read a line at a time.
        one_by_one = Enum.reduce(rows, none, &RecordCalls.read(&2, [&1]))
        assert found(one_by_one) == {:ok, id, said}
      end
    end

    test "is known with nothing said of it, and until then is none", %{none: none} do
      other = [began("other", "Write"), call("other", "Write", @input), line(@read)]
      calls = RecordCalls.read(none, other)
      assert found(calls) == :none
      calls = RecordCalls.read(calls, [line(@call)])
      assert found(calls) == {:ok, @call, nil}
      assert found(RecordCalls.read(calls, other)) == {:ok, @call, nil}
      assert found(RecordCalls.read(calls, [began(@call)])) == {:ok, @call, :started}
    end

    # What was said of a call is kept until the message that makes it is there.
    test "has what was said of it before it was named", %{none: none} do
      calls = RecordCalls.read(none, [line(@declined), result_line(@fetch)])
      assert found(calls) == :none
      calls = RecordCalls.read(calls, [call(@declined, "Bash", @input)])
      assert found(calls) == {:ok, @declined, :declined}
    end

    # Both make the next one theirs, so what became of either could be the other's.
    test "is not told from another of the same words", %{none: none} do
      twins = [line(@call), call("twin", "Bash", @input)]
      calls = RecordCalls.read(none, twins)
      assert found(calls) == :several
      assert found(RecordCalls.read(calls, [began("twin")])) == :several
      open = asked([line(@call)], "Bash", @input)
      assert found(RecordCalls.read(open, [began("twin")])) == :several
    end

    # The next request of the same words is written of after the first has its word.
    test "is settled by its first word, whatever stands after that", %{none: none} do
      settled = [began(@call), line(@call), call("twin", "Bash", @input)]
      settled = settled ++ [result_line(@fetch), began("twin")]
      calls = RecordCalls.read(none, settled)
      assert found(calls) == {:ok, @call, :started}
      assert RecordCalls.read(calls, settled) == calls
    end

    test "is none of a helper's, and no line this code does not read names one", ctx do
      helper = Map.put(line(@call), "isSidechain", true)
      renamed = %{began(@call) | "type" => "call-orchard"}
      rows = [helper, renamed, declined_call(), sent(@declined), sent(@edit) | odd()]
      assert found(RecordCalls.read(ctx.none, rows)) == :none
    end
  end

  # The two prompts that the fixture ends with.
  describe "where a turn runs" do
    @no_terminal "d8f1a3b6-2e47-4c95-a07d-5b9c3e61f280"

    test "is said by its prompt, and by a result in it" do
      [typed, by_sdk] = prompts()
      assert {typed["promptId"], by_sdk["promptId"]} == {@turn, @no_terminal}
      assert RecordCalls.ran_in(typed, @turn) == :terminal
      assert RecordCalls.ran_in(line(@declined), @turn) == :terminal
      assert RecordCalls.ran_in(by_sdk, @no_terminal) == :elsewhere
      # Seen in a session that `claude -p` went on with.
      assert RecordCalls.ran_in(line("toolu_01OnlyBeforeRun000000000"), @turn) == :elsewhere
    end

    test "is no terminal with any other word than a terminal's, and with none" do
      [typed, _] = prompts()

      for entry <- ["sdk-py", "claude-desktop", "orchard", "CLI", "", nil, true] do
        row = Map.put(typed, "entrypoint", entry)
        assert RecordCalls.ran_in(row, @turn) == :elsewhere, inspect(entry)
      end

      assert RecordCalls.ran_in(Map.delete(typed, "entrypoint"), @turn) == :elsewhere
    end

    test "is not said by another turn's line, by a helper's or by one of another kind" do
      [typed, by_sdk] = prompts()
      assert RecordCalls.ran_in(typed, @no_terminal) == nil
      assert RecordCalls.ran_in(by_sdk, @turn) == nil
      assert RecordCalls.ran_in(Map.put(typed, "isSidechain", true), @turn) == nil
      assert RecordCalls.ran_in(Map.delete(typed, "promptId"), @turn) == nil

      # These name the turn as well, or have the word, and say nothing of it.
      assert started()["promptUuid"] == @turn

      for row <- [started(), line(@call) | odd()],
          do: assert(RecordCalls.ran_in(row, @turn) == nil)

      assert RecordCalls.ran_in(Map.put(line(@call), "promptId", @turn), @turn) == nil
    end
  end

  describe "what a line says of a call" do
    test "it began to run" do
      assert said_of(started(), @call) == :started
      assert said_of(started(), @declined) == nil
    end

    test "each result, by what came of the call and who decided it" do
      for {id, said} <- @said do
        assert said_of(result_line(id), id) == said, id
        assert said_of(result_line(id), @call) == nil, id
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
        assert found([line(id)], tool, input) == {:ok, id, nil}
        assert said_in_turn(id) == [{"user", said}]
      end
    end

    test "a server's tool that can change something has a line that it began" do
      made = [line(@server_tool)]

      assert found(made, "mcp__orchard__mark_rows", %{"row" => 12}) == {:ok, @server_tool, nil}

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
      ask = &found(made, "AskUserQuestion", %{"questions" => &1})
      assert ask.([asked]) == {:ok, @question, nil}
      assert ask.([%{asked | "multiSelect" => true}]) == :none
      assert said_in_turn(@question) == [{"user", {:allowed, :hook}}]

      plan = %{
        "plan" =>
          "# Plan: count row 12\n\n1. Read `rows.txt`.\n2. Write the count to `count.txt`.\n",
        "planFilePath" => "/invented/plans/count-the-pears-in-row-twelve.md"
      }

      assert line(@plan)["wireToolInputs"] == %{@plan => %{}}
      assert found([line(@plan)], "ExitPlanMode", plan) == {:ok, @plan, nil}

      assert said_in_turn(@plan) == [
               {"call-started", :started},
               {"user", {:allowed, :hook}}
             ]
    end

    defp said_in_turn(id),
      do: for(row <- @rows, said = said_of(row, id), do: {row["type"], said})

    test "a stop is not the person's No, and a mark that is neither names no one" do
      declined = line(@declined)

      for how <- ["stopped_before_run", "stopped_during_run"] do
        stopped = Map.put(declined, "toolCallEnded", how)
        assert said_of(stopped, @declined) == String.to_existing_atom(how)
      end

      for other <- [nil, false, "true"] do
        unsaid = Map.put(declined, "toolDenialByPerson", other)
        assert said_of(unsaid, @declined) == :ended
      end
    end

    # The kind says only that it did not run. Older marks of a No are the owner named
    # as who refused, with no reason beside it, and the word a call ended by.
    test "a No is told by the person's mark, or by an older one" do
      for kind <- [nil, "orchard", "permission-rule"] do
        unkind = Map.put(line(@declined), "toolDenialKind", kind)
        assert said_of(unkind, @declined) == :declined, inspect(kind)
      end

      older = "toolu_01DeclinedInOlderRecord1"
      by_rule = put_in(line(older), ["permissionDecision", "reasonType"], "rule")
      assert said_of(by_rule, older) == :refused

      refused = "toolu_01RefusedInFermix0000001"
      unmarked = Map.delete(line(refused), "toolDenialByPerson")
      assert said_of(unmarked, refused) == :declined
    end

    # A Yes for longer than once is one, and so is one of a decider yet to come.
    test "a result that says accept was allowed, by a hook or by another than one" do
      id = "toolu_01AllowedInTerminal00001"
      by = &Map.put(line(id), "permissionDecision", &1)

      for source <- ["user_permanent", "orchard", "", nil, 7] do
        accepted = by.(%{"decision" => "accept", "source" => source})
        assert said_of(accepted, id) == {:allowed, :another}, inspect(source)
      end

      assert said_of(by.(%{"decision" => "accept"}), id) == {:allowed, :another}

      for marks <- [%{}, %{"toolCallEnded" => "orchard", "toolDenialKind" => "orchard"}] do
        accepted = by.(%{"decision" => "accept", "source" => "hook"}) |> Map.merge(marks)
        assert said_of(accepted, id) == {:allowed, :hook}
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
          do: assert(said_of(by.(reject), id) == :refused, inspect(reject))

      # Who refused is told by the source alone.
      for kind <- [nil, "orchard", "user-rejected"] do
        unkind = Map.put(line(id), "toolDenialKind", kind)
        assert said_of(unkind, id) == :denied, inspect(kind)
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
        assert {source, said_of(row, @fetch)} == {source, said}
      end
    end

    test "a result with no decision this code knows says only that the call has it" do
      id = "toolu_01AllowedInTerminal00001"

      for decision <- [%{"source" => "hook"}, %{"decision" => "orchard"}, "accept", nil] do
        row = Map.put(line(id), "permissionDecision", decision)
        assert said_of(row, id) == :ended, inspect(decision)
      end
    end

    test "nothing: a line this code does not read" do
      assert said_of(declined_call(), @declined) == nil
      assert said_of(line(@call), @call) == nil

      # What Claude Code sent the model next has the result again, without a mark.
      assert said_of(sent(@declined), @declined) == nil

      interrupted = Enum.find(@rows, &(&1["rowSource"] == "harness"))
      for row <- [interrupted | odd()], do: assert(said_of(row, @call) == nil)

      renamed = %{started() | "type" => "call-orchard"}
      assert said_of(renamed, @call) == nil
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

        assert said_of(bare, id) == said, id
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
      assert [%{kind: "tool_result", status: status}] = Claude.items(row, :phone)
      said = said_of(row, @declined)
      assert {marks, said == :declined} == {marks, status == "declined"}
      stopped? = said in [:stopped_before_run, :stopped_during_run]
      if stopped?, do: assert(status == "stopped", inspect(marks))
      if said == :denied, do: assert(status == "failed", inspect(marks))
    end
  end

  defp found(%{made: _} = calls), do: RecordCalls.found(calls)
  defp found(rows), do: found(rows, "Bash", @input)
  defp found(rows, tool, input), do: found(asked(rows, tool, input))
  defp asked(rows, tool, input), do: RecordCalls.asked(rows, @turn, tool, input)

  # What `row` says of the call `id`, whose own message is there.
  defp said_of(row, id) do
    calls = asked([], "Orchard", %{})
    calls = RecordCalls.read(calls, [call(id, "Orchard", %{}), row])
    assert {:ok, ^id, said} = found(calls)
    said
  end

  # The first line of a call: the message that makes it, or else its result.
  defp line(id), do: Enum.find(@rows, &(&1["type"] in ~w(assistant user) and id in ids(&1)))
  defp result_line(id), do: Enum.find(@rows, &(&1["type"] == "user" and id in ids(&1)))
  defp started, do: Enum.find(@rows, &(&1["type"] == "call-started"))

  defp began(id, tool \\ "Bash"), do: %{started() | "toolUseId" => id, "name" => tool}
  defp prompts, do: Enum.filter(@rows, &is_map_key(&1, "turnPromptId"))
  defp declined_call, do: Enum.find(@rows, &(&1["type"] == "declined-call"))

  # What was sent to the model about the call.
  defp sent(id), do: Enum.find(@rows, &(&1["type"] == "api-request-blob" and id in ids(&1)))

  defp ids(%{"message" => %{"content" => blocks}}) when is_list(blocks),
    do: Enum.map(blocks, &(&1["id"] || &1["tool_use_id"]))

  defp ids(_prompt), do: []

  defp call(id, tool, input) do
    block = %{"type" => "tool_use", "id" => id, "name" => tool, "input" => input}
    put_in(line(@call), ["message", "content"], [block])
  end

  defp blocks(ids),
    do:
      for(id <- ids, do: %{"type" => "tool_use", "id" => id, "name" => "Bash", "input" => @input})

  defp result(id), do: %{"type" => "tool_result", "tool_use_id" => id}
  defp result_of(id), do: %{"role" => "user", "content" => [result(id)]}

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
