defmodule FermixCoding.CodexGoalTest do
  @moduledoc """
  A goal of a Codex session: the turns Codex starts for it by itself are one turn of Fermix's,
  with its stop, its steers and its end, and the owner sets one, goes on with it, pauses it and
  clears it. The frames are those Codex 0.180.0 sent, with invented words.
  """
  use ExUnit.Case, async: true

  alias FermixCoding.Codex

  @access %{"sandbox" => "workspace-write", "reviewer" => "user", "approval" => "on-request"}
  @opened %{
    "thread" => %{"id" => "thread-A", "status" => %{"type" => "idle"}},
    "model" => "meadow",
    "reasoningEffort" => "medium",
    "cwd" => "/orchard",
    "approvalPolicy" => "on-request",
    "approvalsReviewer" => "user",
    "modelProvider" => "openai",
    "sandbox" => %{"type" => "workspaceWrite", "networkAccess" => false, "writableRoots" => []}
  }
  @objective "Label every crate on the shelf"
  @goal %{
    "threadId" => "thread-A",
    "objective" => @objective,
    "status" => "active",
    "tokenBudget" => nil,
    "tokensUsed" => 110,
    "timeUsedSeconds" => 4,
    "createdAt" => 1,
    "updatedAt" => 2
  }
  @shown %{
    "objective" => @objective,
    "state" => "active",
    "tokens_used" => 110,
    "token_limit" => nil,
    "seconds_used" => 4
  }

  describe "a turn of a session with a goal" do
    test "goes on over each turn Codex starts for it, and ends with the one that none follows" do
      s = running("turn-1")
      {s, [goal_told]} = said(s, "turn-1")
      assert goal_told == {:event, %{"type" => "goal", "goal" => @shown}}
      assert {s, [{:after, 30_000, _expiry}]} = ended(s, "turn-1")
      assert {s, [started]} = began(s, "turn-2")

      assert started ==
               {:event, %{"type" => "started", "native_turn" => "turn-2", "model" => "meadow"}}

      # What Codex says is unchanged is told once.
      {s, []} = said(s, "turn-2")
      assert {s, [{:after, 30_000, _expiry}]} = ended(s, "turn-2")
      {s, [_started]} = began(s, "turn-3")
      {s, [{:event, %{"goal" => done}}]} = said(s, "turn-3", %{"status" => "complete"})
      assert done == %{@shown | "state" => "complete"}

      assert {%{stage: :idle}, [{:event, result}]} = ended(s, "turn-3")
      assert result == %{"type" => "result", "outcome" => "completed", "idle" => true}
    end

    test "ends where the goal is paused, blocked, used up its limit or is gone" do
      for status <- ~w(paused blocked budgetLimited complete) do
        {s, _told} = said(running("turn-1"), "turn-1", %{"status" => status})
        assert {%{stage: :idle}, [{:event, %{"outcome" => "completed"}}]} = ended(s, "turn-1")
      end

      {s, _told} = said(running("turn-1"), "turn-1")
      assert {:ok, s, [{:event, %{"type" => "goal", "goal" => nil}}]} = Codex.native(s, cleared())
      assert {%{stage: :idle}, [{:event, %{"outcome" => "completed"}}]} = ended(s, "turn-1")
    end

    test "in a session at rest says of its goal only what is new" do
      {s, _told} = said(running("turn-1"), "turn-1", %{"status" => "paused"})
      {%{stage: :idle} = s, _result} = ended(s, "turn-1")
      {next, _writes} = sent(s, "Stack them")
      assert {:ok, _s, [{:event, %{"type" => "started"}}]} = turn_named(next, 4, "turn-2")

      assert {:ok, s, []} = Codex.native(s, cleared())
      {next, _writes} = sent(s, "Stack them")

      assert {:ok, _s, [{:event, %{"type" => "started"}}, {:event, %{"goal" => nil}}]} =
               turn_named(next, 4, "turn-2")
    end

    test "hears of the goal whichever turn of Codex's the word names, and of no other thread's" do
      s = running("turn-1")

      for turn <- [nil, "turn-0", "turn-1"],
          do: assert({_s, [{:event, %{"type" => "goal"}}]} = said(s, turn))

      other = put_in(goal_note("turn-1", %{}), ["params", "threadId"], "thread-B")
      assert {:ok, ^s, []} = Codex.native(s, other)
    end

    test "ends completed where no turn follows, and its thread does not stay loaded" do
      {s, [{:after, 30_000, expiry}]} = between("turn-1")
      assert {:ok, %{stage: :done}, [{:event, result}]} = Codex.control(s, expiry)
      assert result == %{"type" => "result", "outcome" => "completed"}
    end

    test "is not ended by a wait that was over" do
      {s, [{:after, _ms, first}]} = between("turn-1")
      {s, _started} = began(s, "turn-2")
      assert {:ok, ^s, []} = Codex.control(s, first)
      assert {s, [{:after, _ms, second}]} = ended(s, "turn-2")
      assert {:ok, ^s, []} = Codex.control(s, first)
      assert {:ok, %{stage: :done}, [_result]} = Codex.control(s, second)
    end

    test "fails as any turn does where one of Codex's failed, whatever the goal says" do
      {s, _told} = said(running("turn-1"), "turn-1")
      error = %{"codexErrorInfo" => "serverOverloaded", "message" => "Busy"}

      assert {%{stage: :done}, [{:event, %{"type" => "error", "code" => "provider_busy"}}]} =
               ended(s, "turn-1", %{"status" => "failed", "error" => error})
    end

    test "says that the plan is used up where that is what stopped the goal" do
      {s, _told} = said(running("turn-1"), "turn-1")
      {s, _told} = said(s, "turn-1", %{"status" => "usageLimited"})
      assert {%{stage: :done}, [{:event, failed}]} = ended(s, "turn-1")
      assert %{"type" => "error", "code" => "quota"} = failed

      # One that was stopped for that before fails no later turn.
      {s, _told} = said(running("turn-1"), "turn-1", %{"status" => "usageLimited"})
      assert {%{stage: :idle}, [{:event, %{"outcome" => "completed"}}]} = ended(s, "turn-1")
    end

    test "has no outcome where its program goes between two turns of Codex's" do
      {s, _wait} = between("turn-1")
      assert {:ok, ^s, []} = Codex.exited(s)
    end

    test "waits for none in Plan mode, where Codex does not go on with a goal" do
      s = running("turn-1", mode: "plan")
      {s, _told} = said(s, "turn-1")
      assert {%{stage: :done}, [{:event, result}]} = ended(s, "turn-1")
      assert result == %{"type" => "result", "outcome" => "completed"}
    end
  end

  # Codex goes on with a goal as it opens the thread, in the mode that carries out work, and a
  # message sent then goes into that turn. So the thread opens without Codex's goals.
  describe "a message in Plan mode to a session that had turns before" do
    test "is in a turn of its own, whatever the goal there does" do
      {s, asked} = greeted("thread-A", mode: "plan")
      params = %{"threadId" => "thread-A"}
      assert [_initialized, {:write, %{"id" => id, "method" => "thread/goal/get"} = get}] = asked
      assert get["params"] == params
      assert {:ok, s, [{:write, %{"method" => "thread/resume"} = open}]} = got(s, id, @goal)
      assert %{"features.goals" => false, "model_reasoning_effort" => "high"} = config(open)

      {s, [{:write, %{"method" => "turn/start"}}, {:write, %{"id" => again}}]} =
        s |> bound() |> sent("Plan the shelf")

      assert {:ok, s, [{:event, %{"type" => "goal", "goal" => @shown}}]} = got(s, again, @goal)
      {s, [_started]} = began(s, "turn-1")
      assert {%{stage: :done}, [{:event, result}]} = ended(s, "turn-1")
      assert result == %{"type" => "result", "outcome" => "completed"}
    end

    # A message of another session's sets no goal of the owner's going, and none of its own.
    test "and so is one that is to leave goals alone, whatever there is as it opens" do
      for goal <- [@goal, nil] do
        {s, [_initialized, {:write, open}]} = greeted("thread-A", open: %{"goal" => "held"})
        assert %{"method" => "thread/resume"} = open
        assert %{"features.goals" => false} = config(open)
        {s, [_start, {:write, %{"id" => read}}]} = s |> bound() |> sent("How many crates?")
        {:ok, s, _told} = got(s, read, goal)
        {s, _started} = began(s, "turn-1")
        {:ok, s, _told} = Codex.native(s, goal_note("turn-1", %{}))
        assert {%{stage: :done}, [{:event, result}]} = ended(s, "turn-1")
        assert result == %{"type" => "result", "outcome" => "completed"}
      end
    end

    # Its words could have the agent set itself a goal there.
    test "and a new session or a fork that is to leave goals alone opens without them" do
      for {new, method} <- [{%{}, "thread/start"}, {%{"fork_of" => "thread-B"}, "thread/fork"}] do
        {_s, [_initialized, {:write, open}]} = greeted(nil, open: Map.put(new, "goal", "held"))
        assert %{"method" => ^method} = open
        assert config(open) == %{"features.goals" => false}
        {_s, [_initialized, {:write, open}]} = greeted(nil, open: new)
        assert %{"method" => ^method, "params" => params} = open
        refute is_map_key(params, "config")
      end
    end

    # Nothing goes on with it there, so there is nothing to pause.
    test "is stopped with the goal as it was" do
      {s, [_initialized, _open]} = greeted("thread-A", open: %{"goal" => "held"})
      {s, [_start, {:write, %{"id" => read}}]} = s |> bound() |> sent("How many crates?")
      {s, _started} = began(s, "turn-1")

      {:ok, known, _told} = got(s, read, @goal)

      for s <- [s, known] do
        assert {:ok, s, [{:write, stop}]} = Codex.control(s, %{"type" => "interrupt"})
        assert %{"method" => "turn/interrupt"} = stop
        assert {%{stage: :done}, told} = ended(s, "turn-1", %{"status" => "interrupted"})
        assert {:event, %{"type" => "result", "outcome" => "interrupted"}} = List.last(told)
      end
    end

    # No turn of the goal's begins in that process, so none is waited for and none goes on there.
    test "leaves no thread loaded once its plan is carried out, whatever the goal does then" do
      for status <- ~w(active paused) do
        {s, [_initialized, {:write, %{"id" => id}}]} = greeted("thread-A", mode: "plan")
        {:ok, s, [_open]} = got(s, id, @goal)
        {s, [_start, {:write, %{"id" => again}}]} = s |> bound() |> sent("Plan the shelf")
        {:ok, s, _told} = got(s, again, Map.put(@goal, "status", status))
        {s, _started} = began(%{s | mode: "default"}, "turn-1")
        assert {%{stage: :done}, [{:event, result}]} = ended(s, "turn-1"), status
        assert result == %{"type" => "result", "outcome" => "completed"}
      end
    end

    test "opens the thread as ever where no goal goes on there" do
      paused = %{"result" => %{"goal" => Map.put(@goal, "status", "paused")}}

      for answer <- [paused, %{"result" => %{"goal" => nil}}, %{"error" => %{"message" => "No"}}] do
        {s, [_initialized, {:write, %{"id" => id}}]} = greeted("thread-A", mode: "plan")
        assert {:ok, s, [{:write, open}]} = Codex.native(s, Map.put(answer, "id", id))
        assert config(open) == %{"model_reasoning_effort" => "high"}
        assert %{stage: :bound} = bound(s)
      end
    end
  end

  describe "a session whose goal was set elsewhere" do
    test "is asked for it beside the first message, and its turns go on" do
      {s, writes} = sent(opened("thread-A"), "Count the crates")

      assert [
               {:write, %{"id" => 3, "method" => "turn/start"}},
               {:write, %{"id" => 4, "method" => "thread/goal/get", "params" => asked}}
             ] = writes

      assert asked == %{"threadId" => "thread-A"}
      assert {:ok, s, [{:event, %{"type" => "goal", "goal" => shown}}]} = got(s, 4, @goal)
      assert shown == @shown
      {s, [_started]} = began(s, "turn-1")
      assert {s, [{:after, _ms, _expiry}]} = ended(s, "turn-1")
      assert {_s, [{:event, %{"type" => "started"}}]} = began(s, "turn-2")
    end

    test "has none where Codex names none, or knows of no goals" do
      for answer <- [%{"result" => %{"goal" => nil}}, %{"error" => %{"message" => "No such"}}] do
        {s, _writes} = sent(opened("thread-A"), "Count the crates")
        assert {:ok, s, [told]} = Codex.native(s, Map.put(answer, "id", 4))
        # The engine hears so too: until then it knows nothing of the session's goal.
        assert told == {:event, %{"type" => "goal", "goal" => nil}}
        {s, _started} = began(s, "turn-1")
        assert {%{stage: :idle}, [{:event, %{"outcome" => "completed"}}]} = ended(s, "turn-1")
      end
    end

    test "takes the message into the turn that began as it opened" do
      assert {s, [{:event, %{"type" => "started", "native_turn" => "goal-1"}}]} =
               began(opened("thread-A"), "goal-1")

      assert {s, [{:write, %{"id" => 3, "method" => "turn/start"}}, _get]} =
               sent(s, "Count the crates")

      # Codex names a turn that it never starts, since the message went into that one.
      assert {:ok, s, []} = turn_named(s, 3, "turn-X")
      {:ok, s, _told} = got(s, 4, @goal)
      message = %{"type" => "userMessage", "id" => "m", "content" => []}
      assert {:ok, s, _shown} = item(s, "goal-1", message)
      {s, _told} = said(s, "goal-1", %{"status" => "paused"})
      assert {%{stage: :idle}, [{:event, %{"outcome" => "completed"}}]} = ended(s, "goal-1")
    end

    test "is over as done where the message was in that turn, and none follows it" do
      message = %{"type" => "userMessage", "id" => "m", "content" => []}

      for {named, item?} <- [{"goal-1", false}, {"turn-X", true}] do
        {s, _started} = began(opened("thread-A"), "goal-1")
        {s, _writes} = sent(s, "Count the crates")
        {:ok, s, []} = turn_named(s, 3, named)
        s = if item?, do: s |> item("goal-1", message) |> elem(1), else: s
        {:ok, s, _told} = got(s, 4, @goal)
        {s, [{:after, _ms, _expiry}]} = ended(s, "goal-1")
        {:ok, s, [{:write, %{"id" => id}}]} = Codex.control(s, change("pause"))
        assert {:ok, _s, told} = got(s, id, %{@goal | "status" => "paused"})
        assert {:event, %{"type" => "result", "outcome" => "completed"}} = List.last(told)
      end
    end

    test "waits for the message's own turn where the one that began had ended before it" do
      {s, _started} = began(opened("thread-A"), "goal-1")
      {s, _writes} = sent(s, "Count the crates")
      {:ok, s, _told} = got(s, 4, @goal)
      {s, _told} = said(s, "goal-1", %{"status" => "paused"})
      assert {s, [{:after, _ms, _expiry}]} = ended(s, "goal-1")
      assert {:ok, s, []} = turn_named(s, 3, "turn-1")
      assert {s, [{:event, %{"native_turn" => "turn-1"}}]} = began(s, "turn-1")
      assert {%{stage: :idle}, [{:event, %{"outcome" => "completed"}}]} = ended(s, "turn-1")
    end

    test "follows the turn that began where Codex named the message's first" do
      {s, _writes} = sent(opened("thread-A"), "Count the crates")
      assert {:ok, s, [{:event, %{"native_turn" => "turn-1"}}]} = turn_named(s, 3, "turn-1")
      assert {s, [{:event, %{"native_turn" => "goal-1"}}]} = began(s, "goal-1")
      {:ok, s, _told} = got(s, 4, @goal)
      assert {s, [{:after, _ms, _expiry}]} = ended(s, "goal-1")
      assert {_s, [{:event, %{"native_turn" => "turn-1"}}]} = began(s, "turn-1")
    end

    test "takes the message alone where a turn began and ended before it came" do
      {s, _started} = began(opened("thread-A"), "goal-1")
      assert {%{stage: :bound} = s, []} = ended(s, "goal-1")

      assert {s, [{:write, %{"id" => 3, "method" => "turn/start"}}, _get]} =
               sent(s, "Count the crates")

      assert {:ok, _s, [{:event, %{"native_turn" => "turn-1"}}]} = turn_named(s, 3, "turn-1")
    end

    test "that goes back to an earlier message takes it once Codex did" do
      {s, _started} = began(opened("thread-A"), "goal-1")
      back = %{"type" => "send", "text" => "Use oak", "rewind_to" => "turn-0"}

      assert {:ok, s, [{:write, %{"id" => id, "method" => "thread/revert"}}]} =
               Codex.control(s, back)

      for s <- [s, s |> ended("goal-1") |> elem(0)] do
        assert {:ok, _s, [{:write, %{"id" => 3, "method" => "turn/start"}} | _get]} =
                 Codex.native(s, %{"id" => id, "result" => %{}})
      end
    end

    # Codex ends the turn that runs to shorten the thread, in a turn of its own.
    test "is compressed once Codex ended the turn that began as it opened" do
      compact = &(&1 |> Codex.control(%{"type" => "compact"}) |> elem(1))

      for {s, _started} <- [
            "thread-A" |> opened() |> compact.() |> began("goal-1"),
            {"thread-A" |> opened() |> began("goal-1") |> elem(0) |> compact.(), []}
          ] do
        assert {%{stage: :waiting} = s, [{:after, 30_000, _expiry}]} =
                 ended(s, "goal-1", %{"status" => "interrupted"})

        {:ok, s, _told} = got(s, 4, @goal)
        {s, [_started]} = began(s, "turn-1")

        assert {:ok, s, [_shown]} =
                 item(s, "turn-1", %{"type" => "contextCompaction", "id" => "c"})

        {s, _told} = said(s, "turn-1", %{"status" => "paused"})
        assert {%{stage: :idle}, [{:event, %{"outcome" => "completed"}}]} = ended(s, "turn-1")
      end
    end

    test "is stopped as any session is while it is compressed" do
      {s, _started} = began(opened("thread-A"), "goal-1")
      {:ok, s, asked} = Codex.control(s, %{"type" => "compact"})
      [read] = for {:write, %{"method" => "thread/goal/get", "id" => id}} <- asked, do: id

      {:ok, s, [{:write, %{"method" => "turn/interrupt"}}]} =
        Codex.control(s, %{"type" => "interrupt"})

      # How the goal stands is not said yet, so the turn ends once it is paused.
      assert {s, [{:after, _ms, _expiry}]} = ended(s, "goal-1", %{"status" => "interrupted"})
      assert {:ok, s, told} = got(s, read, @goal)
      assert [pause] = for({:write, %{"method" => "thread/goal/set", "id" => id}} <- told, do: id)
      assert {:ok, %{stage: :done}, told} = got(s, pause, %{@goal | "status" => "paused"})
      assert {:event, %{"type" => "result", "outcome" => "interrupted"}} = List.last(told)
    end
  end

  test "a turn that Codex starts in a session with no goal is refused" do
    {s, _started} = began(running("turn-1"), "turn-1")

    assert {:error, {:unexpected_turn, "turn started in stage running"}} =
             Codex.native(s, start_note("turn-2"))

    new = opened(nil)

    assert {:error, {:unexpected_turn, "turn started in stage bound"}} =
             Codex.native(new, start_note("turn-1"))
  end

  describe "a stop" do
    test "pauses the goal, then ends the turn that runs" do
      {s, _told} = said(running("turn-1"), "turn-1")
      assert {:ok, s, writes} = Codex.control(s, %{"type" => "interrupt"})

      assert [
               {:write, %{"id" => pause, "method" => "thread/goal/set", "params" => paused}},
               {:write, %{"id" => stop, "method" => "turn/interrupt", "params" => ended}}
             ] = writes

      assert paused == %{"threadId" => "thread-A", "status" => "paused", "origin" => "user"}
      assert ended == %{"threadId" => "thread-A", "turnId" => "turn-1"}
      assert {:ok, s, _told} = got(s, pause, %{@goal | "status" => "paused"})
      assert {:ok, s, []} = Codex.native(s, %{"id" => stop, "result" => %{}})

      assert {%{stage: :done}, [{:event, %{"type" => "result", "outcome" => "interrupted"}}]} =
               ended(s, "turn-1", %{"status" => "interrupted"})
    end

    test "that meets a turn's end still ends as stopped, once the goal is paused" do
      {s, _told} = said(running("turn-1"), "turn-1")
      {:ok, s, [{:write, %{"id" => pause}}, _stop]} = Codex.control(s, %{"type" => "interrupt"})
      assert {s, [{:after, _ms, _expiry}]} = ended(s, "turn-1")

      # Codex had begun the next one meanwhile, so that is ended too.
      {began, [_started, {:write, again}]} = began(s, "turn-2")
      assert %{"method" => "turn/interrupt", "params" => %{"turnId" => "turn-2"}} = again
      assert {:ok, began, _told} = got(began, pause, %{@goal | "status" => "paused"})

      assert {_s, [{:event, %{"outcome" => "interrupted"}}]} =
               ended(began, "turn-2", %{"status" => "interrupted"})

      assert {:ok, %{stage: :done}, told} = got(s, pause, %{@goal | "status" => "paused"})
      assert {:event, %{"type" => "result", "outcome" => "interrupted"}} = List.last(told)
    end

    test "between two turns of Codex's pauses the goal, and the turn ends as stopped" do
      {s, _wait} = between("turn-1")
      assert {:ok, s, [{:write, pause}]} = Codex.control(s, %{"type" => "interrupt"})
      assert %{"method" => "thread/goal/set", "params" => %{"status" => "paused"}} = pause

      for answer <- [
            %{"result" => %{"goal" => %{@goal | "status" => "paused"}}},
            %{"error" => %{"message" => "thread not found"}}
          ] do
        assert {:ok, %{stage: :done}, told} = Codex.native(s, Map.put(answer, "id", pause["id"]))
        assert {:event, %{"type" => "result", "outcome" => "interrupted"}} = List.last(told)
      end
    end

    test "of the engine's own leaves the goal as it is, and still ends the turn as stopped" do
      stop = %{"type" => "interrupt", "goal" => "kept"}
      {s, _told} = said(running("turn-1"), "turn-1")
      assert {:ok, s, [{:write, %{"method" => "turn/interrupt"}}]} = Codex.control(s, stop)

      # Whichever came first, its stop or a turn's end.
      for how <- ~w(interrupted completed) do
        assert {%{stage: :done} = over, [{:event, %{"outcome" => "interrupted"}}]} =
                 ended(s, "turn-1", %{"status" => how})

        assert {:ok, _s, []} = Codex.native(over, start_note("turn-2"))
      end

      {s, _wait} = between("turn-1")
      assert {:ok, %{stage: :done}, told} = Codex.control(s, stop)
      assert [{:event, %{"type" => "result", "outcome" => "interrupted"}}] = told
    end

    test "while the goal is being set sets none, or pauses it as soon as Codex has it" do
      {:ok, asked, _first} = Codex.control(opened(nil), aim(nil))
      assert {:ok, over, told} = Codex.control(asked, %{"type" => "interrupt"})
      assert [{:event, %{"type" => "result", "outcome" => "interrupted"}}] = told
      assert {:ok, %{stage: :done}, []} = Codex.native(over, %{"id" => 3, "result" => %{}})

      {:ok, clearing, [{:write, %{"id" => id}}]} =
        Codex.native(asked, %{"id" => 3, "result" => %{}})

      # The one before it is gone by then, and no other is set.
      assert {:ok, s, []} = Codex.control(clearing, %{"type" => "interrupt"})
      gone = %{"id" => id, "result" => %{"cleared" => true}}
      assert {:ok, %{stage: :done}, [{:event, result}]} = Codex.native(s, gone)
      assert %{"type" => "result", "outcome" => "interrupted"} = result

      {:ok, set, [{:write, %{"id" => id}}]} = Codex.native(clearing, gone)
      assert {:ok, s, []} = Codex.control(set, %{"type" => "interrupt"})
      assert {:ok, s, told} = got(s, id, @goal)
      assert [_goal, {:write, %{"id" => pause, "params" => %{"status" => "paused"}}} | _] = told
      assert {:ok, %{stage: :done}, told} = got(s, pause, %{@goal | "status" => "paused"})
      assert {:event, %{"type" => "result", "outcome" => "interrupted"}} = List.last(told)

      # Nothing is paused for the engine's own stop.
      kept = %{"type" => "interrupt", "goal" => "kept"}

      for asked <- [clearing, set] do
        assert {:ok, %{stage: :done}, [{:event, result}]} = Codex.control(asked, kept)
        assert %{"type" => "result", "outcome" => "interrupted"} = result
      end
    end

    # What a session of before has is asked beside its first turn.
    test "before Codex said what the goal is pauses one that turns out to go on" do
      for {state, paused} <- [{"active", 1}, {"complete", 0}, {"blocked", 0}] do
        {s, _writes} = sent(opened("thread-A"), "Count the crates")
        {s, _started} = began(s, "turn-1")
        assert {:ok, s, [{:write, stop}]} = Codex.control(s, %{"type" => "interrupt"})
        assert %{"method" => "turn/interrupt"} = stop
        {s, _wait} = ended(s, "turn-1", %{"status" => "interrupted"})
        assert {:ok, s, told} = got(s, 4, %{@goal | "status" => state})
        pauses = for {:write, %{"id" => id, "method" => "thread/goal/set"}} <- told, do: id
        assert length(pauses) == paused, state

        {s, told} =
          Enum.reduce(pauses, {s, told}, fn id, {s, _told} ->
            {:ok, s, told} = got(s, id, %{@goal | "status" => "paused"})
            {s, told}
          end)

        assert s.stage == :done
        assert {:event, %{"type" => "result", "outcome" => "interrupted"}} = List.last(told)
      end

      # A Codex that has no goals leaves nothing to pause.
      {s, _writes} = sent(opened("thread-A"), "Count the crates")
      {s, _started} = began(s, "turn-1")
      {:ok, s, [_stop]} = Codex.control(s, %{"type" => "interrupt"})
      {s, _wait} = ended(s, "turn-1", %{"status" => "interrupted"})
      none = %{"id" => 4, "error" => %{"message" => "unknown method"}}
      assert {:ok, %{stage: :done}, told} = Codex.native(s, none)
      assert {:event, %{"type" => "result", "outcome" => "interrupted"}} = List.last(told)
    end

    test "of a session whose goal is at rest only ends the turn" do
      {s, _told} = said(running("turn-1"), "turn-1", %{"status" => "paused"})

      assert {:ok, _s, [{:write, %{"method" => "turn/interrupt"}}]} =
               Codex.control(s, %{"type" => "interrupt"})
    end
  end

  describe "a steer" do
    test "between two turns of Codex's waits for the next, and goes into that" do
      {s, _wait} = between("turn-1")
      assert {:ok, s, []} = Codex.control(s, steer("s1", "Use oak"))
      assert {:ok, s, []} = Codex.control(s, steer("s2", "And paint it"))
      assert {s, [_started, {:write, %{"id" => id} = asked}]} = began(s, "turn-2")
      assert %{"method" => "turn/steer", "params" => params} = asked
      assert %{"expectedTurnId" => "turn-2", "input" => [%{"text" => "Use oak"}]} = params

      assert {:ok, _s, [{:event, %{"type" => "accepted", "ref" => "s1"}}, {:write, next}]} =
               Codex.native(s, %{"id" => id, "result" => %{"turnId" => "turn-2"}})

      assert %{"params" => %{"input" => [%{"text" => "And paint it"}]}} = next
    end

    test "that met the end of its turn is asked of the next one" do
      {s, _told} = said(running("turn-1"), "turn-1")
      {:ok, s, [{:write, %{"id" => id}}]} = Codex.control(s, steer("s1", "Use oak"))
      {s, [{:after, _ms, _expiry}]} = ended(s, "turn-1")
      refused = %{"id" => id, "error" => %{"message" => "no active turn to steer"}}

      # Codex says so before the next one began, or after.
      assert {:ok, waiting, []} = Codex.native(s, refused)
      assert {_s, [_started, {:write, again}]} = began(waiting, "turn-2")
      assert again["params"]["expectedTurnId"] == "turn-2"

      assert {s, [_started]} = began(s, "turn-2")
      assert {:ok, s, [{:write, again}]} = Codex.native(s, refused)
      assert %{"id" => id, "params" => %{"expectedTurnId" => "turn-2"}} = again

      # One that the turn it is for refuses is refused.
      assert {:ok, _s, [{:event, %{"type" => "rejected", "ref" => "s1"}}]} =
               Codex.native(s, %{refused | "id" => id})
    end

    test "that none took by the end is not the next turn's of a thread that stays loaded" do
      {s, _wait} = between("turn-1")
      {:ok, s, []} = Codex.control(s, steer("s1", "Use oak"))
      {:ok, s, [{:write, %{"id" => id}}]} = Codex.control(s, change("pause"))
      assert {:ok, %{stage: :idle} = s, _told} = got(s, id, %{@goal | "status" => "paused"})
      {s, [{:write, %{"id" => next}}]} = sent(s, "Count again")
      assert {:ok, _s, told} = turn_named(s, next, "turn-2")
      assert [{:event, %{"type" => "started"}}] = told
    end
  end

  # A helper's question can outlast the turn of Codex's it was asked in.
  test "an answer between two turns of Codex's goes to the one who asked" do
    {s, _told} = said(running("turn-1"), "turn-1")

    ask = %{
      "id" => 71,
      "method" => "item/commandExecution/requestApproval",
      "params" => %{
        "threadId" => "thread-A",
        "turnId" => "turn-1",
        "itemId" => "c1",
        "command" => "make crates",
        "cwd" => "/orchard",
        "availableDecisions" => ["accept", "decline"]
      }
    }

    assert {:ok, s, [{:event, %{"type" => "decision", "ref" => ref} = card}]} =
             Codex.native(s, ask)

    {s, [{:after, _ms, _expiry}]} = ended(s, "turn-1")
    choice = card["choices"] |> hd() |> Map.fetch!("id")
    answer = %{"type" => "answer", "ref" => ref, "choice" => choice, "answers" => %{}}
    assert {:ok, %{stage: :waiting}, [{:write, %{"id" => 71}}]} = Codex.control(s, answer)
    other = %{answer | "ref" => "gone"}
    assert {:ok, _s, [{:event, %{"type" => "rejected"}}]} = Codex.control(s, other)
  end

  describe "setting a goal" do
    test "names what its turns run with, clears the one before and then sets it, in place of a message" do
      for {limit, id} <- [{nil, nil}, {5_000, "thread-A"}] do
        s = opened(id)
        assert {:ok, s, [{:write, first}]} = Codex.control(s, aim(limit))
        assert %{"id" => 3, "method" => "thread/settings/update", "params" => settings} = first
        assert %{"threadId" => "thread-A", "model" => "meadow", "effort" => "high"} = settings
        assert %{"serviceTier" => "priority", "collaborationMode" => mode} = settings
        assert %{"mode" => "default", "settings" => %{"reasoning_effort" => "high"}} = mode

        # Codex goes on with the numbers of a goal that another takes the place of, a done one's
        # too, so that one is cleared first.
        assert {:ok, s, [{:write, second}]} = Codex.native(s, %{"id" => 3, "result" => %{}})
        assert %{"id" => 4, "method" => "thread/goal/clear", "params" => params} = second
        assert params == %{"threadId" => "thread-A", "origin" => "user"}

        assert {:ok, s, told} =
                 Codex.native(s, %{"id" => 4, "result" => %{"cleared" => false}})

        assert {:write, third} = List.last(told)
        assert %{"id" => 5, "method" => "thread/goal/set", "params" => params} = third

        # No limit is said too, since Codex keeps one that is not named.
        assert params == %{
                 "threadId" => "thread-A",
                 "objective" => @objective,
                 "status" => "active",
                 "tokenBudget" => limit,
                 "origin" => "user"
               }

        goal = %{@goal | "tokenBudget" => limit}
        assert {:ok, s, [told, {:after, 30_000, _expiry}]} = got(s, 5, goal)
        assert {:event, %{"goal" => %{"token_limit" => ^limit}}} = told
        assert {s, [{:event, %{"native_turn" => "turn-1"}}]} = began(s, "turn-1")
        assert {_s, [{:after, 30_000, _expiry}]} = ended(s, "turn-1")
      end
    end

    test "on a thread that stays loaded takes its next requests, after what was said there" do
      {idle, [_result]} = ended(running("turn-1"), "turn-1")
      assert {:ok, s, [{:write, %{"id" => 4}}]} = Codex.control(idle, aim(nil))
      assert {:ok, s, [{:write, %{"id" => 5}}]} = Codex.native(s, %{"id" => 4, "result" => %{}})
      assert {:ok, s, [{:write, %{"id" => 6}}]} = Codex.native(s, %{"id" => 5, "result" => %{}})
      # Its first turn can begin before Codex answers.
      assert {s, [_started]} = began(s, "turn-2")
      assert {:ok, s, [{:event, %{"type" => "goal"}}]} = got(s, 6, @goal)
      assert {_s, [{:after, _ms, _expiry}]} = ended(s, "turn-2")
    end

    test "over one that is there tells its own numbers, and never the other's as its own" do
      {s, _told} = said(running("turn-1"), "turn-1", %{"status" => "complete"})
      {idle, [_result]} = ended(s, "turn-1")
      {:ok, s, [_settings]} = Codex.control(idle, aim(200))
      {:ok, s, [{:write, clear}]} = Codex.native(s, %{"id" => 4, "result" => %{}})
      assert %{"id" => id, "method" => "thread/goal/clear"} = clear

      assert {:ok, s, [{:event, %{"type" => "goal", "goal" => nil}}, {:write, %{"id" => set}}]} =
               Codex.native(s, %{"id" => id, "result" => %{"cleared" => true}})

      assert {:ok, s, []} = Codex.native(s, cleared())
      fresh = %{"tokenBudget" => 200, "tokensUsed" => 0, "timeUsedSeconds" => 0}
      assert {:ok, _s, [{:event, told}, _wait]} = got(s, set, Map.merge(@goal, fresh))
      assert %{"goal" => %{"state" => "active", "tokens_used" => 0, "token_limit" => 200}} = told
    end

    test "gives a new session its name once Codex keeps the thread for its goal" do
      open = %{"title" => "Shelf labels"}
      assert {:ok, s, [_settings]} = nil |> opened(open: open) |> Codex.control(aim(nil))
      assert {:ok, s, [_clear]} = Codex.native(s, %{"id" => 3, "result" => %{}})

      assert {:ok, _s, [{:write, %{"method" => "thread/goal/set"}}, {:write, name}]} =
               Codex.native(s, %{"id" => 4, "result" => %{"cleared" => false}})

      assert %{"method" => "thread/name/set", "params" => %{"name" => "Shelf labels"}} = name
    end

    test "while the goal there goes on waits for that one's turn to end" do
      {s, _started} = began(opened("thread-A"), "goal-1")
      assert {:ok, s, [{:write, %{"id" => 3}}]} = Codex.control(s, aim(nil))
      assert {:ok, s, [{:write, %{"id" => 4}}]} = Codex.native(s, %{"id" => 3, "result" => %{}})
      assert {:ok, set, [_none, {:write, _set}]} = Codex.native(s, %{"id" => 4, "result" => %{}})
      assert {:ok, s, [{:event, %{"type" => "goal"}}]} = got(set, 5, @goal)
      assert {s, [{:after, _ms, _expiry}]} = ended(s, "goal-1")
      assert {_s, [{:event, %{"native_turn" => "goal-2"}}]} = began(s, "goal-2")

      # That one's turn can end before Codex has the goal it was asked for.
      assert {s, [{:after, _ms, _expiry}]} = ended(set, "goal-1")
      assert {:ok, s, [{:event, %{"type" => "goal"}}]} = got(s, 5, @goal)
      assert {_s, [{:event, %{"native_turn" => "goal-2"}}]} = began(s, "goal-2")
    end

    test "is stopped while the goal there makes way for it, whichever ends first" do
      {s, _started} = began(opened("thread-A"), "goal-1")
      {:ok, s, [_settings]} = Codex.control(s, aim(nil))
      {:ok, s, [_clear]} = Codex.native(s, %{"id" => 3, "result" => %{}})
      assert {:ok, s, [{:write, stop}]} = Codex.control(s, %{"type" => "interrupt"})
      assert %{"method" => "turn/interrupt"} = stop
      gone = %{"id" => 4, "result" => %{"cleared" => true}}

      assert {:ok, answered, [{:event, %{"type" => "goal", "goal" => nil}}]} =
               Codex.native(s, gone)

      assert {%{stage: :done}, [{:event, %{"outcome" => "interrupted"}}]} =
               ended(answered, "goal-1", %{"status" => "interrupted"})

      assert {s, [{:after, _ms, _expiry}]} =
               ended(s, "goal-1", %{"status" => "interrupted"})

      # What is still said of the one that goes is not taken for the new one's.
      assert {:ok, s, [{:event, %{"type" => "goal"}}]} = Codex.native(s, goal_note("goal-1", %{}))
      assert {:ok, %{stage: :done}, told} = Codex.native(s, gone)
      assert [{:event, %{"goal" => nil}}, {:event, %{"outcome" => "interrupted"}}] = told
    end

    test "ends the turn where Codex takes neither, or begins nothing" do
      refusal = %{"error" => %{"code" => -32_600, "message" => "No"}}
      {:ok, asked, _} = Codex.control(opened(nil), aim(nil))
      assert failed?(Codex.native(asked, Map.put(refusal, "id", 3)), "native_error")
      {:ok, clearing, _} = Codex.native(asked, %{"id" => 3, "result" => %{}})
      assert failed?(Codex.native(clearing, Map.put(refusal, "id", 4)), "native_error")
      {:ok, set, _} = Codex.native(clearing, %{"id" => 4, "result" => %{"cleared" => false}})
      assert failed?(Codex.native(set, Map.put(refusal, "id", 5)), "native_error")
      {:ok, waiting, [_told, {:after, _ms, expiry}]} = got(set, 5, @goal)
      assert failed?(Codex.control(waiting, expiry), "timeout")
    end

    test "ends the turn on an answer that names no goal" do
      {:ok, s, _first} = Codex.control(opened(nil), aim(nil))
      {:ok, s, _clear} = Codex.native(s, %{"id" => 3, "result" => %{}})
      {:ok, s, [{:write, %{"id" => id}}]} = Codex.native(s, %{"id" => 4, "result" => %{}})

      for answer <- [%{}, %{"goal" => nil}, %{"goal" => "set"}] do
        reply = %{"id" => id, "result" => answer}
        assert {:error, :invalid_native_frame} = Codex.native(s, reply)
      end
    end

    test "takes a limit of tokens or none, and nothing beside its text" do
      s = opened(nil)

      for odd <- [
            put_in(aim(nil)["goal"], %{}),
            aim(0),
            aim("5"),
            Map.put(aim(nil), "images", [%{"path" => "/shelf.png"}]),
            Map.put(aim(nil), "skill", %{"name" => "shelf", "path" => "/shelf"}),
            Map.put(aim(nil), "rewind_to", "turn-0")
          ],
          do: assert(Codex.control(s, odd) == {:error, :invalid_control})
    end
  end

  test "a session goes on with a goal that was paused, in a turn with no words" do
    assert {:ok, s, [{:write, %{"id" => 3, "method" => "thread/settings/update"}}]} =
             Codex.control(opened("thread-A"), %{"type" => "resume_goal"})

    assert {:ok, s, [{:write, set}]} = Codex.native(s, %{"id" => 3, "result" => %{}})
    assert %{"id" => 4, "method" => "thread/goal/set", "params" => params} = set
    assert params == %{"threadId" => "thread-A", "status" => "active", "origin" => "user"}
    assert {:ok, s, [_told, {:after, _ms, _expiry}]} = got(s, 4, @goal)
    assert {_s, [{:event, %{"native_turn" => "turn-1"}}]} = began(s, "turn-1")

    worded = %{"type" => "resume_goal", "text" => "Go on"}
    assert Codex.control(opened("thread-A"), worded) == {:error, :invalid_control}
  end

  describe "a goal that is paused or cleared while it goes on" do
    test "lets the turn of Codex's that runs end, and the turn of Fermix's with it" do
      for {action, method, more, answer, state} <- [
            {"pause", "thread/goal/set", %{"status" => "paused"},
             %{"goal" => %{@goal | "status" => "paused"}}, "paused"},
            {"clear", "thread/goal/clear", %{}, %{"cleared" => true}, nil}
          ] do
        {s, _told} = said(running("turn-1"), "turn-1")
        assert {:ok, s, [{:write, asked}]} = Codex.control(s, change(action))
        assert %{"id" => id, "method" => ^method, "params" => params} = asked
        assert params == Map.merge(%{"threadId" => "thread-A", "origin" => "user"}, more)

        # What it is now is there as the change is answered.
        assert {:ok, s, [{:event, %{"type" => "goal", "goal" => goal}}, taken]} =
                 Codex.native(s, %{"id" => id, "result" => answer})

        assert taken == {:event, %{"type" => "accepted", "control" => "goal", "ref" => "g1"}}
        assert goal["state"] == state

        assert {%{stage: :idle}, [{:event, %{"outcome" => "completed", "idle" => true}}]} =
                 ended(s, "turn-1")
      end
    end

    test "between two of its turns ends the turn at once" do
      {s, _wait} = between("turn-1")
      assert {:ok, s, [{:write, %{"id" => id}}]} = Codex.control(s, change("pause"))
      assert {:ok, %{stage: :idle}, told} = got(s, id, %{@goal | "status" => "paused"})

      assert [
               {:event, %{"type" => "goal"}},
               {:event, %{"type" => "accepted"}},
               {:event, %{"type" => "result", "outcome" => "completed"}}
             ] = told
    end

    test "says so where Codex does not do it, and goes on" do
      {s, _told} = said(running("turn-1"), "turn-1")
      assert {:ok, s, [{:write, %{"id" => id}}]} = Codex.control(s, change("clear"))
      error = %{"code" => -32_600, "message" => "No such goal"}
      assert {:ok, s, [{:event, refused}]} = Codex.native(s, %{"id" => id, "error" => error})

      assert refused == %{
               "type" => "rejected",
               "control" => "goal",
               "ref" => "g1",
               "reason" => "goal_unchanged",
               "vendor_message" => "No such goal"
             }

      assert {_s, [{:after, _ms, _expiry}]} = ended(s, "turn-1")
    end

    test "is not asked of Codex before its session is there, nor once the turn is over" do
      assert {:ok, _s, [{:event, %{"type" => "rejected", "control" => "goal"}}]} =
               Codex.control(opened(nil), change("pause"))

      {idle, _result} = ended(running("turn-1"), "turn-1")
      assert {:ok, ^idle, []} = Codex.control(idle, change("pause"))
    end
  end

  defp aim(limit),
    do: %{"type" => "send", "text" => @objective, "goal" => %{"token_limit" => limit}}

  defp change(action), do: %{"type" => "goal", "action" => action, "ref" => "g1"}

  defp failed?({:ok, %{stage: :done}, told}, code),
    do: match?({:event, %{"type" => "error", "code" => ^code}}, List.last(told))

  defp steer(ref, text), do: %{"type" => "steer", "ref" => ref, "text" => text}

  # A session that Codex opened: a new one, or `id`, which has a past.
  defp opened(id, opts \\ []) do
    {s, [_initialized, _open]} = greeted(id, opts)
    bound(s)
  end

  # The program said who it is, and is asked for the session.
  defp greeted(id, opts) do
    spec = %{
      "cwd" => "/orchard",
      "permissions" => Map.merge(@access, Map.new(mode(opts[:mode]))),
      "model" => "meadow",
      "effort" => "high",
      "fast" => true,
      "plan_mode" => true,
      "extra_folders" => []
    }

    open = Map.merge(%{"type" => "open", "native_id" => id}, opts[:open] || %{})
    assert {:ok, s, [_initialize]} = Codex.control(Codex.new(spec), open)
    hello = %{"id" => 1, "result" => %{"userAgent" => "fermix/0.180.0"}}
    assert {:ok, s, asked} = Codex.native(s, hello)
    {s, asked}
  end

  defp bound(s) do
    assert {:ok, s, [{:event, %{"type" => "bound"}}]} =
             Codex.native(s, %{"id" => 2, "result" => @opened})

    s
  end

  defp config(open), do: open["params"]["config"]

  defp mode(nil), do: []
  defp mode(mode), do: [{"mode", mode}]

  defp sent(s, text) do
    assert {:ok, s, writes} = Codex.control(s, %{"type" => "send", "text" => text})
    {s, writes}
  end

  # A turn of a message's in a new session, which runs as `turn`.
  defp running(turn, opts \\ []) do
    {s, [_start]} = nil |> opened(opts) |> sent("Count the crates")
    assert {:ok, s, [{:event, %{"type" => "started"}}]} = turn_named(s, 3, turn)
    s
  end

  # Codex ended `turn`, and its goal goes on.
  defp between(turn) do
    {s, _told} = said(running(turn), turn)
    ended(s, turn)
  end

  defp turn_named(s, id, turn),
    do: Codex.native(s, %{"id" => id, "result" => %{"turn" => %{"id" => turn}}})

  defp got(s, id, goal), do: Codex.native(s, %{"id" => id, "result" => %{"goal" => goal}})

  defp start_note(turn), do: note("turn/started", %{"turn" => %{"id" => turn}})

  defp began(s, turn) do
    assert {:ok, s, told} = Codex.native(s, start_note(turn))
    {s, told}
  end

  defp goal_note(turn, more),
    do: note("thread/goal/updated", %{"turnId" => turn, "goal" => Map.merge(@goal, more)})

  defp said(s, turn, more \\ %{}) do
    assert {:ok, s, told} = Codex.native(s, goal_note(turn, more))
    {s, told}
  end

  defp cleared, do: note("thread/goal/cleared", %{})

  defp item(s, turn, item),
    do: Codex.native(s, note("item/completed", %{"turnId" => turn, "item" => item}))

  defp ended(s, turn, how \\ %{"status" => "completed"}) do
    done = note("turn/completed", %{"turnId" => turn, "turn" => Map.put(how, "id", turn)})
    assert {:ok, s, told} = Codex.native(s, done)
    {s, told}
  end

  defp note(method, params),
    do: %{"method" => method, "params" => Map.put(params, "threadId", "thread-A")}
end
