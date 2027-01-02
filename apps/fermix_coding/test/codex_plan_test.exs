defmodule FermixCoding.CodexPlanTest do
  @moduledoc """
  Codex's plan mode: the mode each turn is told, the card that a turn with a plan ends in, and
  what each answer to it does. The frames are those Codex 0.180.0 sent, with invented words.
  """
  use ExUnit.Case, async: true

  alias FermixCoding.Codex
  alias FermixCoding.Codex.Items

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
  @plan "# Build a shelf\n\n- Cut the boards\n- Join them\n"

  describe "a turn is told its mode" do
    test "with the model and effort chosen for it, which Codex takes from there alone" do
      for mode <- ~w(plan default) do
        {s, _bound} = bound(mode, %{"model" => "meadow", "effort" => "high"})
        {_s, args} = sent(s, "Plan a shelf")
        assert args["collaborationMode"] == told(mode, "meadow", "high")
        assert %{"model" => "meadow", "effort" => "high"} = args
      end
    end

    test "with what the thread itself has where none was chosen, and Default with no set" do
      {s, _bound} = bound("plan", %{"model" => nil, "effort" => nil})
      assert {_s, %{"collaborationMode" => named}} = sent(s, "Plan a shelf")
      assert named == told("plan", "meadow", "medium")

      # The owner's own settings name no mode, and a thread stays in the one it had.
      {s, bound} = bound(nil, %{"permissions" => %{}})
      assert {_s, %{"collaborationMode" => named}} = sent(s, "Count the pears")
      assert named == told("default", "meadow", "medium")
      assert bound["effective"]["mode"] == "default"
    end

    test "not at all by a program that has no modes" do
      for more <- [%{"plan_mode" => false}, %{"plan_mode" => nil}] do
        {s, bound} = bound(nil, more)
        {_s, args} = sent(s, "Count the pears")
        refute is_map_key(args, "collaborationMode")
        refute is_map_key(bound["effective"], "mode")
      end
    end

    test "and the mode is part of what the session runs with, but none of what the thread holds" do
      {_s, bound} = bound("plan")
      assert bound["effective"] == Map.merge(@access, %{"network" => false, "mode" => "plan"})
    end
  end

  describe "a turn that ends with a plan" do
    test "asks what to do with it, with the plan whole, as the card of its step" do
      {s, _bound} = bound("plan")
      {s, _args} = sent(s, "Plan a shelf")
      s = s |> begun("turn-1") |> written("turn-1")
      assert {%{stage: :planned}, [{:event, card}]} = ended(s, "turn-1")

      assert %{"type" => "decision", "kind" => "plan", "title" => "Review the plan"} = card
      assert %{"detail" => @plan, "item_id" => "plan-1", "fields" => []} = card

      assert Enum.map(card["choices"], &{&1["kind"], &1["label"]}) ==
               [{"allow_once", "Approve plan"}, {"deny", "Keep planning"}]
    end

    test "asks of its last plan where it wrote several, and of none that is empty" do
      {s, _bound} = bound("plan")
      {s, _args} = sent(s, "Plan a shelf")
      s = begun(s, "turn-1")
      several = s |> written("turn-1", "first") |> written("turn-1", "second", "plan-2")
      {_s, [{:event, card}]} = ended(several, "turn-1")
      assert %{"detail" => "second", "item_id" => "plan-2"} = card

      assert {%{stage: :idle}, [{:event, %{"outcome" => "completed"}}]} =
               s |> written("turn-1", " \n") |> ended("turn-1")
    end

    test "asks nothing where it has no plan, did not complete, or is in Default" do
      for {mode, plan?, how, outcome} <- [
            {"plan", false, %{"status" => "completed"}, "completed"},
            {"plan", true, %{"status" => "interrupted"}, "interrupted"},
            {"default", true, %{"status" => "completed"}, "completed"}
          ] do
        {s, _bound} = bound(mode)
        {s, _args} = sent(s, "Plan a shelf")
        s = begun(s, "turn-1")
        s = if plan?, do: written(s, "turn-1"), else: s

        assert {_s, [{:event, %{"type" => "result", "outcome" => ^outcome}}]} =
                 ended(s, "turn-1", how)
      end

      {s, _bound} = bound("plan")
      {s, _args} = sent(s, "Plan a shelf")
      failed = %{"status" => "failed", "error" => %{"message" => "Too long"}}
      s = s |> begun("turn-1") |> written("turn-1")
      assert {_s, [{:event, %{"type" => "error"}}]} = ended(s, "turn-1", failed)
    end

    test "asks nothing once the owner asked it to stop, or where it shortened the thread" do
      {s, _bound} = bound("plan")
      {s, _args} = sent(s, "Plan a shelf")
      s = s |> begun("turn-1") |> written("turn-1")
      assert {:ok, s, [{:write, _interrupt}]} = Codex.control(s, %{"type" => "interrupt"})

      assert {%{stage: :done}, [{:event, %{"type" => "result", "outcome" => "completed"}}]} =
               ended(s, "turn-1")

      # Codex may answer the stop, either way, before it says that the turn had ended.
      for answer <- [%{"result" => %{}}, %{"error" => %{"message" => "No turn runs"}}] do
        {s, _bound} = bound("plan")
        {s, _args} = sent(s, "Plan a shelf")
        s = s |> begun("turn-1") |> written("turn-1")
        assert {:ok, s, [{:write, stop}]} = Codex.control(s, %{"type" => "interrupt"})
        assert {:ok, s, _said} = Codex.native(s, Map.put(answer, "id", stop["id"]))

        assert {_s, [{:event, %{"type" => "result", "outcome" => "completed"}}]} =
                 ended(s, "turn-1")
      end

      {s, _bound} = bound("plan")
      assert {:ok, s, [_request]} = Codex.control(s, %{"type" => "compact"})
      s = s |> begun("turn-1") |> item("turn-1", %{"id" => "c", "type" => "contextCompaction"})

      assert {_s, [{:event, %{"outcome" => "completed"}}]} =
               s |> written("turn-1") |> ended("turn-1")
    end
  end

  describe "approving a plan" do
    test "starts Codex's next turn in Default, and the session stays there" do
      {s, card} = planned()
      assert {:ok, s, said} = answered(s, card, "allow_once")
      ref = card["ref"]

      assert [
               {:event, %{"type" => "permitted", "effective" => effective}},
               {:event, %{"type" => "resolved", "ref" => ^ref}},
               {:write, %{"id" => 4, "method" => "turn/start", "params" => args}}
             ] = said

      assert effective == Map.merge(@access, %{"network" => false, "mode" => "default"})
      assert [%{"type" => "text", "text" => "Implement the plan."}] = args["input"]
      assert args["collaborationMode"] == told("default", "meadow", "medium")

      start = %{"id" => 4, "result" => %{"turn" => %{"id" => "turn-2"}}}

      assert {:ok, s, [{:event, %{"type" => "started", "native_turn" => "turn-2"}}]} =
               Codex.native(s, start)

      assert {idle, [{:event, %{"outcome" => "completed", "idle" => true}}]} = ended(s, "turn-2")
      assert {_s, args} = sent(idle, "And paint it", 5)
      assert args["collaborationMode"] == told("default", "meadow", "medium")
    end

    test "keeps what the plan's turn left running, which then ends with the other" do
      {s, _bound} = bound("plan")
      {s, _args} = sent(s, "Plan a shelf")
      watch = %{"id" => "c1", "type" => "commandExecution", "processId" => "7"}
      s = s |> begun("turn-1") |> item("turn-1", watch) |> written("turn-1")
      {s, [{:event, card}]} = ended(s, "turn-1")
      assert {:ok, s, _said} = answered(s, card, "allow_once")

      # A thread with a command still running is not kept loaded.
      assert {%{stage: :done}, [{:event, result}]} = s |> begun("turn-2") |> ended("turn-2")
      refute is_map_key(result, "idle")
    end

    test "shows what Codex is told as no message of the owner's, live and in history" do
      message = %{
        "id" => "msg-1",
        "type" => "userMessage",
        "content" => [%{"type" => "text", "text" => "Implement the plan."}]
      }

      shown = %{
        kind: "user",
        text: "Implement the plan.",
        from: %{title: "Plan approved", agent: "codex", kind: "notice"},
        item_id: "msg-1"
      }

      for audience <- [:desktop, :phone],
          do: assert(Items.items(message, audience, %{}) == [shown])

      {s, card} = planned()
      {:ok, s, _said} = answered(s, card, "allow_once")
      s = begun(s, "turn-2")

      assert {:ok, _s, [{:event, live}]} =
               Codex.native(s, frame("item/completed", "turn-2", %{"item" => message}))

      assert %{"kind" => "user", "item_id" => "msg-1", "from" => from} = live
      assert from == shown.from

      # Typed by the owner, it is theirs, and the live view has it before Codex says it.
      {s, _bound} = bound("default")
      {s, _args} = sent(s, "Implement the plan.")
      typed = frame("item/completed", "turn-1", %{"item" => message})
      assert {:ok, _s, []} = s |> begun("turn-1") |> Codex.native(typed)
    end
  end

  test "to keep planning ends the turn, and the next message goes on in Plan" do
    {s, card} = planned()
    ref = card["ref"]

    assert {:ok, %{stage: :idle} = idle, said} = answered(s, card, "deny")

    assert said == [
             {:event, %{"type" => "resolved", "ref" => ref}},
             {:event, %{"type" => "result", "outcome" => "completed", "idle" => true}}
           ]

    assert {_s, %{"collaborationMode" => %{"mode" => "plan"}}} = sent(idle, "Use oak", 4)
  end

  test "a reason to keep planning is the owner's next message, in Plan and in the same turn" do
    {s, card} = planned()
    assert Enum.map(card["choices"], & &1["reason"]) == [nil, true]
    ref = card["ref"]
    answer = Map.put(reply(card, "deny"), "reason", "Use oak")
    assert {:ok, s, [resolved, {:write, start}]} = Codex.control(s, answer)
    assert resolved == {:event, %{"type" => "resolved", "ref" => ref}}
    assert %{"id" => 4, "method" => "turn/start", "params" => args} = start
    assert [%{"type" => "text", "text" => "Use oak"}] = args["input"]
    assert args["collaborationMode"] == told("plan", "meadow", "medium")

    # Their words show once the turn that has them began, and as Codex says them no more.
    start = %{"id" => 4, "result" => %{"turn" => %{"id" => "turn-2"}}}
    assert {:ok, s, [started, {:event, said}]} = Codex.native(s, start)
    assert {:event, %{"type" => "started", "native_turn" => "turn-2"}} = started
    assert said == %{"type" => "said", "text" => "Use oak"}

    # It can end in a plan again, which can be carried out.
    assert {s, [{:event, again}]} = s |> written("turn-2") |> ended("turn-2")
    assert {:ok, s, [_permitted, _resolved, {:write, start}]} = answered(s, again, "allow_once")
    assert %{"id" => 5, "params" => %{"collaborationMode" => %{"mode" => "default"}}} = start
    start = %{"id" => 5, "result" => %{"turn" => %{"id" => "turn-3"}}}
    assert {:ok, _s, [{:event, %{"type" => "started"}}]} = Codex.native(s, start)
  end

  test "a card takes one answer, of those it offers" do
    {s, card} = planned()
    other = %{"type" => "answer", "ref" => card["ref"], "choice" => "none", "answers" => %{}}
    assert Codex.control(s, other) == {:error, :invalid_choice}
    filled = %{reply(card, "allow_once") | "answers" => %{"wood" => "oak"}}
    assert Codex.control(s, filled) == {:error, :invalid_choice}

    assert {:ok, s, _said} = answered(s, card, "allow_once")

    for s <- [s, begun(s, "turn-2")] do
      assert {:ok, _s, [{:event, %{"type" => "rejected", "control" => "answer"}}]} =
               answered(s, card, "deny")
    end
  end

  test "a stop while the card waits ends the turn as stopped, with nothing sent to Codex" do
    {s, _card} = planned()

    assert {:ok, %{stage: :done}, [{:event, result}]} =
             Codex.control(s, %{"type" => "interrupt"})

    assert result == %{"type" => "result", "outcome" => "interrupted"}

    assert {:ok, _s, [{:event, %{"type" => "rejected", "control" => "steer"}}]} =
             Codex.control(s, %{"type" => "steer", "ref" => "r", "text" => "Use oak"})
  end

  test "a program that ends while the card waits had completed its turn" do
    {s, card} = planned()
    assert {:ok, %{stage: :done}, said} = Codex.exited(s)

    assert said == [
             {:event, %{"type" => "resolved", "ref" => card["ref"]}},
             {:event, %{"type" => "result", "outcome" => "completed"}}
           ]

    # In a turn of Codex's that runs, what ends with the program is the turn.
    {:ok, s, _said} = answered(s, card, "allow_once")
    assert {:ok, ^s, []} = Codex.exited(s)
  end

  test "what a helper asks beside the card is answered as any request is" do
    {s, _bound} = bound("plan")
    {s, _args} = sent(s, "Plan a shelf")
    helper = %{"type" => "subAgentActivity", "id" => "h", "kind" => "started"}
    helper = Map.merge(helper, %{"agentThreadId" => "thread-B", "agentPath" => "/root/count"})
    s = s |> begun("turn-1") |> item("turn-1", helper) |> written("turn-1")
    {s, [{:event, plan}]} = ended(s, "turn-1")

    for {id, place} <- [{21, :beside_the_card}, {22, :once_the_plan_is_sent}] do
      assert {:ok, s, [{:event, card}]} = Codex.native(s, command(id))

      s =
        if place == :beside_the_card,
          do: s,
          else: s |> answered(plan, "allow_once") |> elem(1)

      assert {:ok, _s, [{:write, %{"id" => ^id, "result" => %{"decision" => "accept"}}}]} =
               answered(s, card, "allow_once")
    end
  end

  defp command(id) do
    params = %{"threadId" => "thread-B", "turnId" => "turn-B", "itemId" => "i"}
    params = Map.merge(params, %{"command" => "ls", "availableDecisions" => ["accept"]})
    %{"id" => id, "method" => "item/commandExecution/requestApproval", "params" => params}
  end

  defp told(mode, model, effort) do
    settings = %{
      "model" => model,
      "reasoning_effort" => effort,
      "developer_instructions" => nil
    }

    %{"mode" => mode, "settings" => settings}
  end

  defp bound(mode, more \\ %{}) do
    set = if mode, do: Map.put(@access, "mode", mode), else: @access

    spec = %{
      "cwd" => "/orchard",
      "permissions" => set,
      "model" => "meadow",
      "plan_mode" => true,
      "extra_folders" => []
    }

    s = Codex.new(Map.merge(spec, more))
    assert {:ok, s, [_initialize]} = Codex.control(s, %{"type" => "open", "native_id" => nil})
    hello = %{"id" => 1, "result" => %{"userAgent" => "fermix/0.180.0"}}
    assert {:ok, s, [_initialized, {:write, open}]} = Codex.native(s, hello)
    for key <- ~w(mode collaborationMode), do: refute(is_map_key(open["params"], key))
    assert {:ok, s, [{:event, bound}]} = Codex.native(s, %{"id" => 2, "result" => @opened})
    {s, bound}
  end

  defp sent(s, text, id \\ 3) do
    assert {:ok, s, [{:write, %{"id" => ^id, "method" => "turn/start", "params" => args}}]} =
             Codex.control(s, %{"type" => "send", "text" => text})

    {s, args}
  end

  # A turn in Plan that wrote its plan and ended, and the card it ended in.
  defp planned do
    {s, _bound} = bound("plan")
    {s, _args} = sent(s, "Plan a shelf")
    assert {s, [{:event, card}]} = s |> begun("turn-1") |> written("turn-1") |> ended("turn-1")
    {s, card}
  end

  defp answered(s, card, kind), do: Codex.control(s, reply(card, kind))

  defp reply(card, kind) do
    choice = Enum.find(card["choices"], &(&1["kind"] == kind))
    %{"type" => "answer", "ref" => card["ref"], "choice" => choice["id"], "answers" => %{}}
  end

  defp begun(s, turn) do
    start = frame("turn/started", turn, %{"turn" => %{"id" => turn}})
    assert {:ok, s, [{:event, %{"type" => "started"}}]} = Codex.native(s, start)
    s
  end

  defp written(s, turn, text \\ @plan, id \\ "plan-1") do
    plan = %{"id" => id, "type" => "plan"}
    start = frame("item/started", turn, %{"item" => Map.put(plan, "text", "")})
    assert {:ok, s, _none} = Codex.native(s, start)
    grown = frame("item/plan/delta", turn, %{"itemId" => id, "delta" => text})
    assert {:ok, s, [{:event, %{"kind" => "plan", "phase" => "delta"}}]} = Codex.native(s, grown)
    s |> item(turn, Map.put(plan, "text", text)) |> said(turn)
  end

  # What Codex says beside its plan comes after it.
  defp said(s, turn),
    do: item(s, turn, %{"id" => "msg", "type" => "agentMessage", "text" => "Here it is."})

  defp item(s, turn, item) do
    assert {:ok, s, _shown} = Codex.native(s, frame("item/completed", turn, %{"item" => item}))
    s
  end

  defp ended(s, turn, how \\ %{"status" => "completed"}) do
    done = frame("turn/completed", turn, %{"turn" => Map.put(how, "id", turn)})
    assert {:ok, s, told} = Codex.native(s, done)
    {s, told}
  end

  defp frame(method, turn, params) do
    about = %{"threadId" => "thread-A", "turnId" => turn}
    %{"method" => method, "params" => Map.merge(about, params)}
  end
end
