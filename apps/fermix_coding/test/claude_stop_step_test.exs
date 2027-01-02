defmodule FermixCoding.ClaudeStopStepTest do
  @moduledoc """
  A command or a helper of Claude Code's that runs in the background, stopped by itself while
  the turn goes on: which of them the engine hears of, what Claude Code is asked, and what
  comes of its answer.
  """
  use ExUnit.Case, async: true

  alias FermixCoding.Claude
  alias FermixCoding.Wire

  describe "what can be stopped" do
    test "is each command and helper that a step of the turn left running, until it ends" do
      s = running()
      assert {:ok, s, [told]} = Claude.native(s, started("shell", "use-water"))
      assert told == stoppable(["use-water"])
      assert {:ok, s, [told]} = Claude.native(s, helper("scout", "use-count"))
      assert told == stoppable(["use-count", "use-water"])

      # Word of one that runs says nothing new.
      progress = %{started("shell", "use-water") | "subtype" => "task_progress"}
      assert {:ok, ^s, []} = Claude.native(s, progress)

      assert {:ok, s, [told]} = Claude.native(s, ended("shell", "use-water"))
      assert told == stoppable(["use-count"])
      assert {:ok, ^s, []} = Claude.native(s, ended("shell", "use-water"))
      assert {:ok, _s, [told]} = Claude.native(s, ended("scout", "use-count"))
      assert told == stoppable([])
    end

    test "leaves with the end of a helper, whose step then says how it ended" do
      s = running()
      call = %{"type" => "tool_use", "id" => "use-count", "name" => "Agent"}
      call = Map.put(call, "input", %{"description" => "Count the pears"})
      said = %{"type" => "assistant", "session_id" => s.id, "message" => %{"content" => [call]}}
      assert {:ok, s, [{:event, %{"kind" => "subagent"}}]} = Claude.native(s, said)
      assert {:ok, s, [_told]} = Claude.native(s, helper("scout", "use-count"))
      assert {:ok, _s, [{:event, item}, told]} = Claude.native(s, ended("scout", "use-count"))
      assert %{"item_id" => "use-count", "phase" => "final", "status" => "stopped"} = item
      assert told == stoppable([])
    end

    test "is none that the agent waits for, that no step is named of, or that a helper started" do
      s = running()
      call = %{"type" => "tool_use", "id" => "use-own", "name" => "Bash", "input" => %{}}
      own = %{"type" => "assistant", "parent_tool_use_id" => "use-count"}
      own = Map.merge(own, %{"session_id" => s.id, "message" => %{"content" => [call]}})
      assert {:ok, s, []} = Claude.native(s, own)

      for frame <- [
            Map.put(started("shell", "use-water"), "is_backgrounded", false),
            Map.delete(started("shell", "use-water"), "tool_use_id"),
            started("shell", ""),
            started("shell", String.duplicate("u", 129)),
            started("shell", "use-own")
          ] do
        assert {:ok, next, []} = Claude.native(s, frame)
        assert {:ok, ^next, [refused]} = Claude.control(next, stop("use-water"))
        assert refused == no("a", nil)
        assert {:ok, _next, []} = Claude.native(next, ended("shell", nil))
      end
    end
  end

  describe "a stop" do
    test "asks Claude Code to stop the task of the step, and nothing else of the turn ends" do
      s = running()
      {:ok, s, _told} = Claude.native(s, started("shell", "use-water"))
      {:ok, s, _told} = Claude.native(s, helper("scout", "use-count"))

      assert {:ok, asked, [{:write, request}]} = Claude.control(s, stop("use-water"))
      assert %{"type" => "control_request", "request_id" => key} = request
      assert request["request"] == %{"subtype" => "stop_task", "task_id" => "shell"}

      assert {:ok, s, [{:event, taken}]} = Claude.native(asked, answer(key, "success"))
      assert Wire.accepted(taken) == {:ok, "stop_step", "a"}
      assert s.stage == :running
      refute s.stopped

      # Claude Code says itself that it ended, and a second answer is nobody's.
      assert {:ok, s, [told]} = Claude.native(s, ended("shell", "use-water"))
      assert told == stoppable(["use-count"])
      assert {:ok, ^s, []} = Claude.native(s, answer(key, "success"))
    end

    test "that Claude Code refuses is refused, with its words for the engine's log" do
      s = running()
      {:ok, s, _told} = Claude.native(s, started("shell", "use-water"))
      assert {:ok, s, [{:write, request}]} = Claude.control(s, stop("use-water"))

      refusal = put_in(answer(request["request_id"], "error"), ["response", "error"], "No task")
      assert {:ok, s, [refused]} = Claude.native(s, refusal)
      assert refused == no("a", "No task")
      assert {:ok, "stop_step", "not_stopped", "a"} = Wire.rejected(elem(refused, 1))

      # The step is still there to stop until Claude Code says that it ended.
      assert {:ok, _s, [{:write, _request}]} = Claude.control(s, stop("use-water", "b"))
    end

    test "is asked for each step by itself, and each answer is that of its own" do
      s = running()
      {:ok, s, _told} = Claude.native(s, started("shell", "use-water"))
      {:ok, s, _told} = Claude.native(s, started("other", "use-rake"))
      {:ok, s, [{:write, first}]} = Claude.control(s, stop("use-water", "a"))
      {:ok, s, [{:write, second}]} = Claude.control(s, stop("use-rake", "b"))
      assert second["request"]["task_id"] == "other"

      assert {:ok, s, [{:event, taken}]} =
               Claude.native(s, answer(second["request_id"], "success"))

      assert Wire.accepted(taken) == {:ok, "stop_step", "b"}
      assert {:ok, _s, [refused]} = Claude.native(s, answer(first["request_id"], "error"))
      assert refused == no("a", nil)
    end

    test "reaches a helper that the turn waits for once its own words are over" do
      s = running()
      {:ok, s, _told} = Claude.native(s, helper("scout", "use-count"))
      assert {:ok, %{stage: :held} = s, [{:after, _, _}]} = Claude.native(s, result(s.id))
      assert {:ok, s, [{:write, request}]} = Claude.control(s, stop("use-count"))
      assert request["request"]["task_id"] == "scout"
      assert {:ok, s, [_taken]} = Claude.native(s, answer(request["request_id"], "success"))
      assert s.stage == :held
    end

    test "is refused once the turn was asked to stop, and answered by none that is over" do
      s = running()
      {:ok, s, _told} = Claude.native(s, started("shell", "use-water"))
      {:ok, stopping, [_interrupt]} = Claude.control(s, %{"type" => "interrupt"})
      assert {:ok, ^stopping, [refused]} = Claude.control(stopping, stop("use-water"))
      assert refused == no("a", nil)

      # The engine answered it as the turn ended.
      {:ok, asked, [{:write, request}]} = Claude.control(s, stop("use-water"))
      assert {:ok, %{stage: :done} = over, _} = Claude.native(asked, result(s.id))
      assert {:ok, ^over, []} = Claude.native(over, answer(request["request_id"], "success"))
      assert {:ok, ^over, []} = Claude.control(over, stop("use-water"))
    end

    test "whose answer comes as the session rests is no word from it" do
      s = running()
      {:ok, s, _told} = Claude.native(s, started("shell", "use-water"))
      {:ok, s, [{:write, request}]} = Claude.control(s, stop("use-water"))
      {:ok, s, _told} = Claude.native(s, ended("shell", "use-water"))
      assert {:ok, s, [{:write, _first}]} = Claude.native(s, result(s.id))
      idle = rested(s)
      assert idle.stage == :idle
      assert {:ok, ^idle, []} = Claude.native(idle, answer(request["request_id"], "success"))
      assert {:ok, ^idle, []} = Claude.control(idle, stop("use-water"))
    end
  end

  defp stoppable(steps), do: {:event, %{"type" => "stoppable", "item_ids" => steps}}

  defp no(ref, words) do
    event = %{"type" => "rejected", "control" => "stop_step", "reason" => "not_stopped"}
    event = Map.put(event, "ref", ref)
    {:event, if(words, do: Map.put(event, "vendor_message", words), else: event)}
  end

  defp stop(step, ref \\ "a"), do: %{"type" => "stop_step", "ref" => ref, "item_id" => step}

  defp answer(key, word) do
    response = %{"subtype" => word, "request_id" => key}
    %{"type" => "control_response", "response" => response}
  end

  defp started(task, step) do
    %{
      "type" => "system",
      "subtype" => "task_started",
      "session_id" => "session-A",
      "task_id" => task,
      "tool_use_id" => step,
      "task_type" => "local_bash",
      "description" => "Water the north row"
    }
  end

  defp helper(task, step) do
    helps = %{"task_type" => "local_agent", "is_backgrounded" => true, "spawn_depth" => 1}
    Map.merge(started(task, step), helps)
  end

  defp ended(task, step) do
    %{
      "type" => "system",
      "subtype" => "task_notification",
      "session_id" => "session-A",
      "task_id" => task,
      "tool_use_id" => step,
      "status" => "stopped"
    }
  end

  defp result(id) do
    %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "session_id" => id,
      "queued_turn_count" => 0
    }
  end

  # Claude Code answers twice that it takes no more of other sessions' messages.
  defp rested(s) do
    Enum.reduce(1..2, s, fn _n, %{closing: {key, _left}} = s ->
      assert {:ok, s, _told} = Claude.native(s, answer(key, "success"))
      s
    end)
  end

  defp running do
    s = Claude.new(%{"session_id" => "session-A", "cwd" => "/orchard"})

    assert {:ok, s, [{:write, open}]} =
             Claude.control(s, %{"type" => "open", "native_id" => nil})

    told = %{"claude_code_version" => "2.1.370", "current_permission_mode" => "default"}
    about = %{"subtype" => "success", "request_id" => open["request_id"], "response" => told}
    hello = %{"type" => "control_response", "response" => about}
    assert {:ok, s, [{:event, %{"type" => "bound"}}]} = Claude.native(s, hello)
    assert {:ok, s, [_message]} = Claude.control(s, %{"type" => "send", "text" => "Water it"})

    init = %{
      "type" => "system",
      "subtype" => "init",
      "cwd" => "/orchard",
      "session_id" => "session-A",
      "permissionMode" => "default",
      "model" => "meadow"
    }

    assert {:ok, s, [_started]} = Claude.native(s, init)
    s
  end
end
