defmodule FermixCoding.ClaudeTest do
  use ExUnit.Case, async: true
  alias FermixCoding.Claude
  alias FermixCoding.Driver

  defp opened(mode) do
    id = Driver.uuid()
    s = Claude.new(%{"session_id" => id, "permissions" => %{"mode" => mode}, "cwd" => "/project"})
    assert {:ok, s, [{:write, init}]} = Claude.control(s, %{"type" => "open", "native_id" => nil})
    assert init["request"]["subtype"] == "initialize"

    response = %{
      "type" => "control_response",
      "response" => %{
        "subtype" => "success",
        "request_id" => init["request_id"],
        "response" => %{
          "claude_code_version" => "2.1.348",
          "current_permission_mode" => if(mode == "manual", do: "default", else: mode),
          "sandbox_enabled" => false
        }
      }
    }

    {s, id, response}
  end

  defp running(mode \\ "manual") do
    {s, id, init} = opened(mode)

    assert {:ok, s, [{:event, %{"type" => "bound", "native_id" => ^id, "effective" => policy}}]} =
             Claude.native(s, init)

    assert policy == %{"mode" => mode, "bash_sandbox" => false}

    assert {:ok, s,
            [{:write, %{"type" => "user", "message" => %{"content" => [%{"text" => "Go"}]}}}]} =
             Claude.control(s, %{"type" => "send", "text" => "Go"})

    assert {:ok, s, [{:event, %{"type" => "started"}}]} =
             Claude.native(s, %{
               "type" => "system",
               "subtype" => "init",
               "cwd" => "/project",
               "session_id" => id,
               "permissionMode" => mode,
               "model" => "actual"
             })

    {s, id}
  end

  test "only native structured requests become live permission cards" do
    {s, id} = running()

    rule = %{
      "type" => "addRules",
      "rules" => [%{"toolName" => "Bash", "ruleContent" => "make test"}],
      "behavior" => "allow",
      "destination" => "session"
    }

    call = %{
      "subtype" => "can_use_tool",
      "tool_name" => "Bash",
      "tool_use_id" => "bash1",
      "input" => %{"command" => "make test"},
      "permission_suggestions" => [rule]
    }

    assert {:ok, s, [{:event, card}]} =
             Claude.native(s, %{
               "type" => "control_request",
               "request_id" => "request",
               "request" => call
             })

    assert card["kind"] == "command"
    assert card["detail"] =~ "make test"
    assert Enum.map(card["choices"], & &1["kind"]) == ~w(allow_once allow_session deny cancel)

    req = %{
      "type" => "answer",
      "ref" => card["ref"],
      "choice" => Enum.at(card["choices"], 1)["id"],
      "answers" => %{}
    }

    assert {:ok, s,
            [
              {:write,
               %{
                 "type" => "control_response",
                 "response" => %{"request_id" => "request", "response" => payload}
               }}
            ]} = Claude.control(s, req)

    assert payload == %{
             "behavior" => "allow",
             "updatedInput" => call["input"],
             "toolUseID" => "bash1",
             "updatedPermissions" => [rule]
           }

    assert {:error, _} = Claude.control(s, req)

    result = %{
      "type" => "user",
      "session_id" => id,
      "message" => %{
        "content" => [%{"type" => "tool_result", "tool_use_id" => "bash1", "content" => "ok"}]
      }
    }

    assert {:ok, _, [{:event, %{"type" => "resolved"}}, _]} = Claude.native(s, result)
  end

  test "a structured question needs the exact answer, and a terminal answer expires the handle" do
    {s, _} = running()

    data = %{
      "questions" => [
        %{"question" => "Which?", "options" => [%{"label" => "Blue"}], "multiSelect" => false}
      ]
    }

    call = %{
      "subtype" => "can_use_tool",
      "tool_name" => "AskUserQuestion",
      "tool_use_id" => "q1",
      "input" => data
    }

    event = %{"type" => "control_request", "request_id" => "req", "request" => call}
    assert {:ok, s, [{:event, c}]} = Claude.native(s, event)
    assert c["kind"] == "question"
    field = hd(c["fields"])["id"]

    req = %{
      "type" => "answer",
      "ref" => c["ref"],
      "choice" => hd(c["choices"])["id"],
      "answers" => %{field => "Blue"}
    }

    assert {:ok, _, [{:write, resp}]} = Claude.control(s, req)
    assert get_in(resp, ~w(response response updatedInput answers)) == %{"Which?" => "Blue"}

    assert {:ok, s, [{:event, %{"type" => "resolved"}}]} =
             Claude.native(s, %{"type" => "control_cancel_request", "request_id" => "req"})

    assert {:error, _} = Claude.control(s, req)
  end

  test "model output, thought blocks and native auto approvals never become questions" do
    {s, id} = running("auto")

    blocks = [
      %{"type" => "thinking", "thinking" => "hidden"},
      %{"type" => "text", "text" => "Please confirm"},
      %{
        "type" => "tool_use",
        "name" => "Write",
        "id" => "native",
        "input" => %{"content" => "source"}
      }
    ]

    assert {:ok, s, actions} =
             Claude.native(s, %{
               "type" => "assistant",
               "session_id" => id,
               "message" => %{"content" => blocks}
             })

    assert Enum.all?(actions, &match?({:event, %{"type" => "item"}}, &1))
    refute inspect(actions) =~ "hidden"
    refute inspect(actions) =~ "source"

    assert {:ok, _, [{:event, %{"type" => "result", "outcome" => "completed"}}]} =
             Claude.native(
               s,
               %{
                 "type" => "result",
                 "subtype" => "success",
                 "session_id" => id,
                 "is_error" => false
               }
             )

    assert {:error, _} =
             Claude.native(s, %{
               "type" => "result",
               "subtype" => "success",
               "session_id" => "another",
               "is_error" => false
             })
  end

  test "usage from the final result is a turn total and never double counts reasoning" do
    {s, id} = running()

    event = %{
      "type" => "result",
      "subtype" => "success",
      "session_id" => id,
      "is_error" => false,
      "usage" => %{
        "input_tokens" => 18,
        "output_tokens" => 42,
        "output_tokens_details" => %{"reasoning_tokens" => 20}
      }
    }

    assert {:ok, _,
            [
              {:event,
               %{"kind" => "usage", "scope" => "turn", "output" => 42, "reasoning" => 20}},
              {:event, %{"type" => "result"}}
            ]} = Claude.native(s, event)
  end

  test "plan and accept edits are not interchangeable, and interruption uses the control stream" do
    {s, _, init} = opened("plan")

    assert {:error, :incompatible} =
             Claude.native(
               s,
               put_in(init, ~w(response response current_permission_mode), "acceptEdits")
             )

    {s, _} = running("plan")

    assert {:ok, _, [{:write, %{"request" => %{"subtype" => "interrupt"}}}]} =
             Claude.control(s, %{"type" => "interrupt"})
  end
end
