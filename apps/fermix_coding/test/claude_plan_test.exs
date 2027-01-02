defmodule FermixCoding.ClaudePlanTest do
  @moduledoc """
  What the owner can do with a plan that Claude Code asks about in a turn of Fermix's: let it
  go on, in a mode they choose, or have it plan on, with their words on why.
  """
  use ExUnit.Case, async: true

  alias FermixCoding.Claude
  alias FermixCoding.Claude.Approvals

  # Claude Code's own words, in its terminal, before those of the person who refused a step.
  @refused "The user doesn't want to proceed with this tool use. The tool use was rejected " <>
             "(eg. if it was a file edit, the new_string was NOT written to the file). " <>
             "To tell you how to proceed, the user said:\n"
  @plan "# Build a shelf\n\n- Cut the boards\n- Join them\n"

  describe "the choices" do
    test "are the modes that the launch says its turn can go on in, and two refusals" do
      yes = {"allow_once", "Approve plan", nil}
      edits = {"allow_session", "Approve, and accept edits", nil}
      auto = {"allow_session", "Approve, in auto mode", nil}
      no = [{"deny", "Keep planning", true}, {"cancel", "Deny and stop", nil}]

      for {modes, more} <- [
            {~w(acceptEdits auto), [edits, auto]},
            {~w(acceptEdits), [edits]},
            {[], []},
            {nil, []},
            # No other is one to go on in, whatever a launch names.
            {~w(plan manual bypassPermissions), []}
          ] do
        {_s, card} = modes |> running() |> asked()
        shown = for c <- card["choices"], do: {c["kind"], c["label"], c["reason"]}
        assert shown == [yes | more] ++ no
      end
    end

    test "are a yes and a no alone in a terminal" do
      place = %{dir: "/orchard", home: nil}

      assert {:ok, card, _replies} =
               Approvals.terminal_card("ExitPlanMode", %{"plan" => @plan}, [], place)

      assert [
               %{"kind" => "allow_once", "label" => "Approve plan"} = yes,
               %{"kind" => "deny", "label" => "Deny"} = no
             ] = card["choices"]

      for choice <- [yes, no], do: assert(Enum.sort(Map.keys(choice)) == ~w(id kind label))
    end

    test "are those of any tool where the request asks for more than the plan" do
      input = %{"plan" => @plan, "allowedPrompts" => [%{"tool" => "Bash", "prompt" => "test"}]}
      {_s, card} = ~w(acceptEdits) |> running() |> asked(input)

      assert Enum.map(card["choices"], & &1["label"]) == ["Allow once", "Deny", "Deny and stop"]
      refute Enum.any?(card["choices"], &is_map_key(&1, "reason"))
    end
  end

  describe "a yes" do
    test "without more goes back to Claude Code's default mode, which the engine hears" do
      {s, card} = ~w(acceptEdits auto) |> running() |> asked()
      ref = card["ref"]
      assert {:ok, s, [{:write, answer}, permitted, resolved]} = taken(s, card, "Approve plan")
      assert allowed(answer) == %{"updatedInput" => %{"plan" => @plan}}
      assert permitted == permitted("manual")
      assert resolved == {:event, %{"type" => "resolved", "ref" => ref}}
      assert {:ok, _s, _told} = Claude.native(s, init(s.id, "default"))
      assert {:error, {:incompatible, _why}} = Claude.native(s, init(s.id, "acceptEdits"))
    end

    test "with a mode tells Claude Code that mode for the session, and the engine too" do
      for {label, mode} <- [
            {"Approve, and accept edits", "acceptEdits"},
            {"Approve, in auto mode", "auto"}
          ] do
        {s, card} = ~w(acceptEdits auto) |> running() |> asked()
        assert {:ok, s, [{:write, answer}, permitted, _resolved]} = taken(s, card, label)
        set = %{"type" => "setMode", "mode" => mode, "destination" => "session"}

        assert allowed(answer) ==
                 %{"updatedInput" => %{"plan" => @plan}, "updatedPermissions" => [set]}

        assert permitted == permitted(mode)
        assert {:ok, _s, _told} = Claude.native(s, init(s.id, mode))
        assert {:error, {:incompatible, _why}} = Claude.native(s, init(s.id, "default"))
      end
    end

    test "to a plan made outside plan mode changes the mode only where it names one" do
      {s, card} = ~w(acceptEdits) |> running("manual") |> asked()
      assert {:ok, _s, [{:write, _}, _resolved]} = taken(s, card, "Approve plan")

      assert {:ok, _s, [{:write, _}, permitted, _resolved]} =
               taken(s, card, "Approve, and accept edits")

      assert permitted == permitted("acceptEdits")
    end
  end

  describe "a no" do
    test "tells Claude the owner's reason, or that they declined, and planning goes on" do
      said = {:event, %{"type" => "said", "text" => "Use oak"}}

      for {reason, message, shown} <- [
            {"Use oak", @refused <> "Use oak", [said]},
            {nil, "The owner declined.", []}
          ] do
        {s, card} = ~w(acceptEdits) |> running() |> asked()

        assert {:ok, s, [{:write, answer}, {:event, %{"type" => "resolved"}} | ^shown]} =
                 taken(s, card, "Keep planning", reason)

        assert %{"behavior" => "deny", "message" => ^message, "interrupt" => false} =
                 result(answer)

        assert result(answer)["decisionClassification"] == "user_reject"
        refute s.stopped
        assert {:ok, _s, _told} = Claude.native(s, init(s.id, "plan"))
      end
    end

    test "that stops the turn goes with no reason" do
      {s, card} = ~w(acceptEdits) |> running() |> asked()
      assert {:ok, s, [{:write, answer}, _resolved]} = taken(s, card, "Deny and stop")

      assert %{"message" => "The owner declined.", "interrupt" => true} = result(answer)
      assert s.stopped
    end
  end

  # The live view has the words from the answer, and history from what Claude Code keeps of it,
  # as it does of a step refused in a terminal.
  test "the words a step was refused with show as the owner's" do
    for {words, shown} <- [
          {"Use oak\nand no nails", ["Use oak\nand no nails"]},
          {"  ", []}
        ] do
      assert [%{kind: "tool_result", status: "declined"} | items] =
               @refused |> Kernel.<>(words) |> refusal("refused") |> Claude.items(:phone)

      assert for(%{kind: "user", text: text} <- items, do: text) == shown
      assert length(items) == length(shown)
    end

    for {told, ended} <- [{"The owner declined.", "refused"}, {@refused <> "Use oak", "failed"}] do
      assert [%{kind: "tool_result"}] = told |> refusal(ended) |> Claude.items(:phone)
    end
  end

  defp refusal(told, ended) do
    result = %{
      "type" => "tool_result",
      "tool_use_id" => "use-plan",
      "is_error" => true,
      "content" => told
    }

    %{
      "type" => "user",
      "uuid" => "row-A",
      "toolCallEnded" => ended,
      "message" => %{"role" => "user", "content" => [result]}
    }
  end

  defp permitted(mode) do
    {:event, %{"type" => "permitted", "effective" => %{"mode" => mode, "bash_sandbox" => false}}}
  end

  # A turn at work, started in `mode`, whose launch named `modes` to go on in.
  defp running(modes, mode \\ "plan") do
    s =
      Claude.new(%{
        "session_id" => "session-A",
        "cwd" => "/orchard",
        "permissions" => %{"mode" => mode},
        "modes_after_plan" => modes
      })

    assert {:ok, s, [{:write, open}]} =
             Claude.control(s, %{"type" => "open", "native_id" => nil})

    told = %{
      "claude_code_version" => "2.1.370",
      "current_permission_mode" => if(mode == "manual", do: "default", else: mode),
      "sandbox_enabled" => false
    }

    about = %{"subtype" => "success", "request_id" => open["request_id"], "response" => told}
    hello = %{"type" => "control_response", "response" => about}
    assert {:ok, s, [{:event, %{"type" => "bound"}}]} = Claude.native(s, hello)
    assert {:ok, s, [_message]} = Claude.control(s, %{"type" => "send", "text" => "Plan it"})
    named = if mode == "manual", do: "default", else: mode
    assert {:ok, s, [_started]} = Claude.native(s, init(s.id, named))
    s
  end

  # As the next turn of Claude Code's in the same one of Fermix's says it, once the first
  # has ended with a helper's report still to come.
  defp init(id, mode) do
    %{
      "type" => "system",
      "subtype" => "init",
      "cwd" => "/orchard",
      "session_id" => id,
      "permissionMode" => mode,
      "model" => "meadow"
    }
  end

  defp asked(s, input \\ %{"plan" => @plan}) do
    call = %{
      "subtype" => "can_use_tool",
      "tool_name" => "ExitPlanMode",
      "tool_use_id" => "use-plan",
      "input" => input
    }

    request = %{"type" => "control_request", "request_id" => "ask", "request" => call}
    assert {:ok, s, [{:event, %{"type" => "decision"} = card}]} = Claude.native(s, request)
    {s, card}
  end

  defp taken(s, card, label, reason \\ nil) do
    choice = Enum.find(card["choices"], &(&1["label"] == label))

    answer = %{
      "type" => "answer",
      "ref" => card["ref"],
      "choice" => choice["id"],
      "answers" => %{}
    }

    answer = if reason, do: Map.put(answer, "reason", reason), else: answer

    with {:ok, s, told} <- Claude.control(s, answer), do: {:ok, %{s | stage: :held}, told}
  end

  defp result(%{"response" => %{"request_id" => "ask", "response" => result}}), do: result

  defp allowed(answer) do
    assert %{"behavior" => "allow", "toolUseID" => "use-plan"} = result(answer)
    Map.drop(result(answer), ~w(behavior toolUseID))
  end
end
