defmodule FermixCoding.AcpCompactTest do
  @moduledoc """
  A turn that only shortens its session (`compact`), at the command that Antigravity's program has
  for it: what the program is sent, how the turn ends, and what the command is in the session read
  back. The program says no word of a compaction: its answer tells that a model wrote in the turn.
  """
  use ExUnit.Case, async: true

  alias FermixCoding.Acp
  alias FermixCoding.Acp.Items
  alias FermixTestSupport.FakeAgy

  @session "11111111-aaaa-4aaa-8aaa-000000000001"
  @open %{"type" => "open", "native_id" => nil, "fork_of" => nil}
  @compact %{"type" => "compact"}
  @plain %{"type" => "result", "outcome" => "completed"}
  @unmade %{"type" => "error", "code" => "not_compacted"}
  @closed "The garden is closed for today."
  # What a model wrote in the turn, which the answer of a turn has that one stood behind.
  @wrote %{"inputTokens" => 300, "outputTokens" => 90, "totalTokens" => 390}

  describe "the turn" do
    test "is the program's own command, which takes no words" do
      assert {:ok, state, [{:write, sent}]} = Acp.control(bound(), @compact)
      assert %{"id" => 3, "method" => "session/prompt", "params" => params} = sent
      command = [%{"type" => "text", "text" => "/compact"}]
      assert params == %{"sessionId" => @session, "prompt" => command}

      for words <- ["Keep the shelf", "", nil],
          do: assert(refused?(bound(), Map.put(@compact, "text", words)))

      # Not before its session is there, and not while a turn runs.
      {opening, [{:write, %{"method" => "session/new"}}]} = greeted()
      for state <- [Acp.new(launch()), opening, state], do: assert(refused?(state, @compact))
    end

    test "is done where a model wrote for it and the program said nothing" do
      assert [%{"type" => "started", "native_turn" => name}, @plain] = said([], @wrote)
      assert is_binary(name)
      # Its count of the session comes with that, and changes nothing.
      assert [%{"type" => "started"}, @plain] = said([used(700)], @wrote)

      # That it thought is shown, as in any turn, and changes nothing of how it ends.
      thought = FakeAgy.thought(@session, "step-1", "Which shelf?")
      assert [%{"type" => "started"}, thinks, @plain] = said([thought, used(700)], @wrote)
      assert %{"type" => "item", "kind" => "progress", "phase" => "thinking"} = thinks
    end

    test "failed where the session was not shortened, in the words that the program has for it" do
      words = FakeAgy.reply(@session, "step-1", @closed)
      dug = call("call_a", %{"title" => "Dig", "status" => "completed"})
      digs = call("call_b", %{"title" => "Dig", "status" => "in_progress"})
      told = Map.put(@unmade, "vendor_message", @closed)

      for {name, steps, wrote, ended} <- [
            {"nothing at all", [], nil, @unmade},
            # It counts a session as it opens one, and that can come behind the command.
            {"a count with no model behind it", [used(700)], nil, @unmade},
            {"a model that wrote nothing", [used(700)], %{@wrote | "outputTokens" => 0}, @unmade},
            {"what it wrote in no number", [], %{@wrote | "outputTokens" => "many"}, @unmade},
            {"words that a model wrote", [words, used(700)], @wrote, told},
            {"words of the program's own", [words], nil, told},
            {"a call", [dug, used(700)], @wrote, @unmade},
            {"a call it never ended", [digs, used(700)], @wrote, @unmade},
            {"words that stand before a call", [words, dug, used(700)], @wrote, told},
            {"the owner's own message again", [FakeAgy.asked(@session, "/compact")], nil, @unmade}
          ],
          do: assert({name, List.last(said(steps, wrote))} == {name, ended})

      # What it said is shown as any reply is.
      replies = for %{"kind" => "reply", "phase" => "final"} = r <- said([words], nil), do: r
      assert [%{"item_id" => "step-1", "text" => @closed}] = replies
    end

    test "ends as a message's turn does where it was stopped, or the program could not run it" do
      assert {:ok, state, [{:write, %{"method" => "session/cancel"}}]} =
               Acp.control(asked(), %{"type" => "interrupt"})

      {_state, actions} = answered(state, 3, %{"stopReason" => "cancelled"})
      assert List.last(events(actions)) == %{"type" => "result", "outcome" => "interrupted"}

      for reason <- ~w(max_tokens max_turn_requests refusal) do
        ended = %{"type" => "error", "code" => "native_error", "vendor_message" => reason}
        assert List.last(said([used(700)], @wrote, reason)) == ended
      end

      for {number, code} <- [{-32_603, "native_error"}, {-32_000, "signed_out"}] do
        {_state, actions} = erred(asked(), 3, number, @closed)
        ended = %{"type" => "error", "code" => code, "vendor_message" => @closed}
        assert List.last(events(actions)) == ended
      end
    end

    # The owner can type the command too, and is answered as to any message.
    test "is no message's, whatever the message says" do
      send = %{"type" => "send", "text" => "/compact", "images" => []}

      ends = fn steps ->
        assert {:ok, state, [{:write, _prompt}]} = Acp.control(bound(), send)
        steps |> ended(state, nil) |> List.last()
      end

      words = FakeAgy.reply(@session, "step-1", @closed)
      assert ends.([used(700)]) == @plain
      assert ends.([]) == @plain
      assert ends.([words]) == Map.put(@plain, "unmetered", true)
    end
  end

  describe "the command in a session read back" do
    @message %{"type" => "message", "role" => "user", "at" => 2, "pictures" => 0}
    @alone Map.put(@message, "text", "/compact")

    test "stands for the compaction where nothing answered it" do
      assert Items.compact() == "/compact"
      compaction = %{"type" => "compaction", "role" => "user", "at" => 2}
      assert Items.unanswered(@alone) == compaction
      named = Map.put(@alone, "id", "message-2")
      assert Items.unanswered(named) == Map.put(compaction, "id", "message-2")

      for other <- [
            %{named | "pictures" => 1},
            %{named | "text" => "/compact now"},
            %{named | "text" => " /compact"},
            %{named | "text" => "/compactx"},
            %{named | "role" => "agent"},
            %{"type" => "call", "id" => "call_a", "at" => 2, "title" => "/compact"}
          ],
          do: assert(Items.unanswered(other) == other)
    end

    test "is the one line of a compaction, and no step" do
      record = Items.unanswered(Map.put(@alone, "id", "message-2"))

      for audience <- [:desktop, :phone],
          do: assert([%{kind: "compaction", item_id: "message-2"}] = shown(record, audience))

      assert Items.step(record, "/garden") == nil
    end

    # The owner's messages have no ID there, and nothing is said between these.
    test "is a message of its own, whatever the owner asks next" do
      steps = for text <- ~w(/compact /compact Count), do: FakeAgy.asked(@session, text)
      assert texts(steps) == ["/compact", "/compact", "Count"]

      # With words it is a message that the owner typed, and no compaction.
      typed = for text <- ["/compact", " keep the shelf"], do: FakeAgy.asked(@session, text)
      assert [%{"text" => "/compact keep the shelf"} = record] = records(typed)
      assert Items.unanswered(record) == record
    end
  end

  defp shown(record, audience) do
    items = Acp.items(record, audience, %{})
    for item <- items, do: assert(Map.keys(item) -- [:kind, :item_id] == [])
    items
  end

  # --- the driver -------------------------------------------------------------

  defp launch(more \\ %{}) do
    launch = %{"cwd" => "/garden", "env" => %{"HOME" => "/Users/someone"}}
    launch = Map.merge(launch, %{"mode" => "interactive", "reopen" => "resume"})
    launch |> Map.put("denied", "goes_on") |> Map.merge(more)
  end

  # The steps of the fake, as its lines would come.
  defp hear(state, steps) do
    Enum.reduce(List.wrap(steps), {state, []}, fn {:say, message}, {state, said} ->
      assert {:ok, state, actions} = Acp.native(state, message)
      {state, said ++ actions}
    end)
  end

  defp answered(state, id, result),
    do: hear(state, {:say, %{"jsonrpc" => "2.0", "id" => id, "result" => result}})

  defp erred(state, id, code, words) do
    error = %{"code" => code, "message" => words}
    hear(state, {:say, %{"jsonrpc" => "2.0", "id" => id, "error" => error}})
  end

  defp events(actions), do: for({:event, event} <- actions, do: event)
  defp refused?(state, control), do: Acp.control(state, control) == {:error, :invalid_control}
  defp used(tokens), do: FakeAgy.used(@session, tokens)

  defp call(id, fields),
    do: FakeAgy.update(@session, "tool_call", Map.put(fields, "toolCallId", id))

  defp greeted do
    assert {:ok, state, [{:write, %{"id" => 1}}]} = Acp.control(Acp.new(launch()), @open)
    answered(state, 1, FakeAgy.greeting())
  end

  # What is said of a session before its message goes in is no count of the turn's.
  defp bound do
    {state, [{:write, %{"id" => 2}}]} = greeted()
    {state, _said} = answered(state, 2, FakeAgy.opened(@session))
    {state, []} = hear(state, used(900))
    state
  end

  defp asked do
    assert {:ok, state, [{:write, %{"id" => 3}}]} = Acp.control(bound(), @compact)
    state
  end

  # All that a turn says which was asked to shorten its session, to its end: `wrote` is what
  # its answer says a model wrote in it, nil for an answer that says nothing of one.
  defp said(steps, wrote, reason \\ "end_turn"), do: ended(steps, asked(), wrote, reason)

  defp ended(steps, state, wrote, reason \\ "end_turn") do
    {state, said} = hear(state, steps)

    answer =
      if wrote, do: %{"stopReason" => reason, "usage" => wrote}, else: %{"stopReason" => reason}

    {_state, last} = answered(state, 3, answer)
    events(said ++ last)
  end

  # --- a session read back ----------------------------------------------------

  defp texts(steps), do: Enum.map(records(steps), & &1["text"])

  defp records(steps) do
    replay = %{"type" => "replay", "native_id" => @session, "cwd" => "/garden"}
    reader = Acp.new(launch(%{"mode" => "account"}))

    assert {:ok, state, [{:write, %{"id" => 1}}, {:after, _ms, _late}]} =
             Acp.control(reader, replay)

    {state, [{:write, %{"id" => 2}}]} = answered(state, 1, FakeAgy.greeting())
    {state, said} = hear(state, steps)
    {_state, last} = answered(state, 2, %{})
    for %{"record" => record} <- events(said ++ last), do: record
  end
end
