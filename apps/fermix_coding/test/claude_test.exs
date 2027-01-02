defmodule FermixCoding.ClaudeTest do
  use ExUnit.Case, async: true
  alias FermixCoding.Claude
  alias FermixCoding.Claude.Approvals
  alias FermixCoding.Driver

  # What a session's CLI is told as it comes to rest, and before the next
  # message of one that rested.
  @refusing {:write,
             %{
               "request" => %{
                 "subtype" => "apply_flag_settings",
                 "settings" => %{"crossSessionInbound" => "refuse"}
               }
             }}
  @accepting {:write,
              %{
                "request" => %{
                  "subtype" => "apply_flag_settings",
                  "settings" => %{"crossSessionInbound" => "accept"}
                }
              }}

  defp opened(mode, spec \\ %{}, open \\ %{}) do
    id = Driver.uuid()

    s =
      Claude.new(
        Map.merge(
          %{"session_id" => id, "permissions" => %{"mode" => mode}, "cwd" => "/project"},
          spec
        )
      )

    open = Map.merge(%{"type" => "open", "native_id" => nil}, open)
    assert {:ok, s, [{:write, init}]} = Claude.control(s, open)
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

  test "any Claude release binds, and a reply naming no release does not" do
    {s, id, init} = opened("manual")
    newer = put_in(init, ~w(response response claude_code_version), "2.2.0")

    assert {:ok, _, [{:event, %{"type" => "bound", "native_id" => ^id}}]} =
             Claude.native(s, newer)

    nameless = update_in(init, ~w(response response), &Map.delete(&1, "claude_code_version"))

    assert {:error, {:unexpected_turn, "initialize response names no version"}} =
             Claude.native(s, nameless)
  end

  test "a refusal ends the turn on the word for its check and names the check" do
    {s, id, init} = opened("manual", %{"expected_model" => "model-a"})

    assert {:error, {:binding_mismatch, "session id differs"}} =
             Claude.native(s, %{claude_text(id) | "session_id" => Driver.uuid()})

    assert {:error, {:binding_mismatch, "init for another folder in stage opening"}} =
             Claude.native(s, %{follow_up(id) | "cwd" => "/elsewhere"})

    refused = put_in(init, ~w(response subtype), "error")

    assert {:error, {:unexpected_turn, "control response other than initialize's success"}} =
             Claude.native(s, refused)

    assert {:ok, s, _} = Claude.native(s, init)
    assert {:ok, sent, _} = Claude.control(s, %{"type" => "send", "text" => "Go"})
    ours = %{follow_up(id) | "model" => "model-a"}

    assert {:error, {:incompatible, "permission mode manual asked, acceptEdits reported"}} =
             Claude.native(sent, %{ours | "permissionMode" => "acceptEdits"})

    assert {:error, {:incompatible, "model model-a asked, model-b reported"}} =
             Claude.native(sent, %{ours | "model" => "model-b"})

    assert {:error, {:incompatible, "model model-a asked, none reported"}} =
             Claude.native(sent, Map.delete(ours, "model"))

    assert {:ok, %{stage: :running}, [{:event, %{"type" => "started"}}]} =
             Claude.native(sent, ours)
  end

  test "pictures go to Claude as Base64 blocks before the text, and only as read pictures" do
    {s, _id, init} = opened("manual")
    assert {:ok, s, [{:event, %{"type" => "bound"}}]} = Claude.native(s, init)
    picture = %{"media_type" => "image/png", "data" => "iVBORw0KGgo="}

    assert {:ok, _, [{:write, user}]} =
             Claude.control(s, %{"type" => "send", "text" => "Go", "images" => [picture]})

    assert user["message"]["content"] == [
             %{
               "type" => "image",
               "source" => %{
                 "type" => "base64",
                 "media_type" => "image/png",
                 "data" => "iVBORw0KGgo="
               }
             },
             %{"type" => "text", "text" => "Go"}
           ]

    for bad <- [
          [%{picture | "media_type" => "image/svg+xml"}],
          [%{picture | "data" => ""}],
          [%{"path" => "/copies/shot.png", "media_type" => "image/png", "bytes" => 10}],
          List.duplicate(picture, 9)
        ] do
      assert {:error, :invalid_control} =
               Claude.control(s, %{"type" => "send", "text" => "Go", "images" => bad})
    end
  end

  test "a large command is passed for a full denial-only projection without losing the negative choices" do
    {s, _} = running()

    call = %{
      "subtype" => "can_use_tool",
      "tool_name" => "Bash",
      "tool_use_id" => "cmd",
      "input" => %{"command" => String.duplicate("a", 42_000)}
    }

    assert {:ok, _, [{:event, card}]} =
             Claude.native(s, %{
               "type" => "control_request",
               "request_id" => "r",
               "request" => call
             })

    assert Enum.map(card["choices"], & &1["kind"]) == ~w(deny cancel)
    assert card["blocked_reason"] == "action_too_large"
  end

  # A session in the owner's own terminal asks through a hook, which takes what a live
  # request takes but for a stop: there is no turn of Fermix's.
  describe "the card of a request a terminal's session makes" do
    @place %{dir: "/project", home: "/invented/owner"}
    @question %{
      "questions" => [
        %{
          "question" => "Which rows?",
          "header" => "Rows",
          "options" => [%{"label" => "Odd", "description" => "1, 3, 5"}, %{"label" => "Even"}],
          "multiSelect" => true
        },
        %{"question" => "Which ladder?", "options" => [%{"label" => "The long one"}]}
      ]
    }
    @plan %{"plan" => "## Plan\n\n1. Count row 12\n", "planFilePath" => "/p/plan.md"}
    @tests %{"command" => "mix test", "description" => "Run the tests"}

    test "is a turn's own card, less the choice that stops the turn" do
      edit = %{"file_path" => "/project/rows.txt", "old_string" => "a", "new_string" => "b"}

      for {tool, input, suggested, kinds} <- [
            {"Bash", @tests, [], ~w(allow_once deny)},
            {"Bash", @tests, [rule("mix test", "session"), rule("mix test", "localSettings")],
             ~w(allow_once allow_session save_rule deny)},
            {"Edit", Map.put(edit, "replace_all", false), [], ~w(allow_once deny)},
            {"Write", %{"file_path" => "/project/new.txt", "content" => ""}, [],
             ~w(allow_once deny)},
            {"mcp__orchard__count", %{"row" => 12}, [], ~w(allow_once deny)},
            {"AskUserQuestion", @question, [], ~w(submit deny)},
            {"ExitPlanMode", @plan, [], ~w(allow_once deny)},
            # One that asks for more than its plan is shown raw, as a turn's own is.
            {"ExitPlanMode", Map.put(@plan, "allowedPrompts", []), [], ~w(allow_once deny)}
          ] do
        assert {:ok, card, replies} = Approvals.terminal_card(tool, input, suggested, @place)
        own = asked_in_a_turn(tool, input, suggested)
        same = ~w(type kind title detail fields)
        assert Map.take(card, same) == Map.take(own, same)
        assert card["item_id"] == nil
        assert Enum.map(card["choices"], & &1["kind"]) == kinds
        go_on = Enum.reject(own["choices"], &(&1["kind"] == "cancel"))
        said = &Enum.map(&1, fn choice -> Map.delete(choice, "id") end)
        # A plan has more to choose from in a turn of Fermix's.
        if card["kind"] != "plan", do: assert(said.(card["choices"]) == said.(go_on))
        assert Enum.sort(Map.keys(replies)) == Enum.sort(for c <- card["choices"], do: c["id"])
      end
    end

    # An app takes a card whose detail is blank for one it was not shown whole, and
    # offers no more than a refusal.
    test "always says something of what is asked" do
      asked = fn tool, input ->
        assert {:ok, card, _replies} = Approvals.terminal_card(tool, input, nil, @place)
        {card["kind"], card["detail"]}
      end

      assert asked.("AskUserQuestion", @question) ==
               {"question", "Choose an answer or type a reply."}

      assert asked.("ExitPlanMode", @plan) == {"plan", @plan["plan"]}
      # A plan with nothing in it has no plan's card, and its raw one says so.
      assert {"tool", detail} = asked.("ExitPlanMode", %{"plan" => " \n"})
      assert Jason.decode!(detail)["input"] == %{"plan" => " \n"}
    end

    test "offers a rule only as Claude Code suggests one for this very tool" do
      kept = rule("mix test", "localSettings")
      write = put_in(kept, ["rules"], [%{"toolName" => "Write", "ruleContent" => "rows.txt"}])
      mode = %{"type" => "setMode", "mode" => "acceptEdits", "destination" => "session"}
      suggested = [write, mode, rule("*", "session"), rule(" ** ", "localSettings"), kept]
      assert {:ok, card, replies} = Approvals.terminal_card("Bash", @tests, suggested, @place)
      assert Enum.map(card["choices"], & &1["kind"]) == ~w(allow_once save_rule deny)
      saved = Enum.at(card["choices"], 1)
      assert replies[saved["id"]] == kept
      assert Enum.sort(Map.keys(saved["rule"])) == ~w(destination impact match revoke)
      assert saved["rule"]["match"] == "Bash(mix test)"

      # Claude Code sends no list where it suggests nothing.
      for none <- [nil, %{}, "mix test", List.duplicate(kept, 9)] do
        assert {:ok, card, _replies} = Approvals.terminal_card("Bash", @tests, none, @place)
        assert Enum.map(card["choices"], & &1["kind"]) == ~w(allow_once deny)
      end
    end

    test "is none when it could not be shown whole, or would show nothing" do
      long = String.duplicate("a", 42_000)
      asked = &Approvals.terminal_card(&1, &2, nil, @place)
      assert asked.("Bash", %{"command" => long}) == {:error, :too_long_to_show}
      assert asked.("ExitPlanMode", %{"plan" => long}) == {:error, :too_long_to_show}
      assert asked.("Bash", %{"command" => " \n"}) == {:error, :nothing_to_show}

      for odd <- [%{}, %{"questions" => []}, %{"questions" => [%{"question" => "Which?"}]}],
          do: assert(asked.("AskUserQuestion", odd) == {:error, :invalid_question})
    end

    # What the hook was seen to take in real sessions, and nothing beside it.
    test "is answered in the hook's words, with what the answer holds" do
      told = &Approvals.terminal_decision/4
      kept = rule("mix test", "localSettings")
      assert told.("Bash", @tests, :allow, %{}) == {:ok, %{"behavior" => "allow"}}

      assert told.("Bash", @tests, kept, %{}) ==
               {:ok, %{"behavior" => "allow", "updatedPermissions" => [kept]}}

      # Claude Code takes an allow of a plan and of a question only with their input.
      for plan <- [@plan, Map.put(@plan, "allowedPrompts", [])] do
        assert told.("ExitPlanMode", plan, :allow, %{}) ==
                 {:ok, %{"behavior" => "allow", "updatedInput" => plan}}
      end

      answers = %{"Which rows?" => ["Odd", "Even"], "Which ladder?" => "Neither"}
      answered = Map.put(@question, "answers", answers)

      assert told.("AskUserQuestion", @question, :submit, answers) ==
               {:ok, %{"behavior" => "allow", "updatedInput" => answered}}

      # A no is one whatever an app sends with it.
      for {tool, input} <- [
            {"Bash", @tests},
            {"ExitPlanMode", @plan},
            {"AskUserQuestion", @question}
          ],
          given <- [%{}, answers] do
        assert told.(tool, input, :deny, given) ==
                 {:ok, %{"behavior" => "deny", "message" => "The owner declined."}}
      end
    end

    test "has no word for an answer that none of its choices gives" do
      some = %{"Which rows?" => "Odd"}
      kept = rule("mix test", "localSettings")

      for {tool, input, value, answers} <- [
            {"Bash", @tests, :allow, some},
            {"Bash", @tests, kept, some},
            {"Bash", @tests, :submit, some},
            {"Bash", @tests, :stop, %{}},
            {"Bash", @tests, nil, %{}},
            {"ExitPlanMode", @plan, :submit, some},
            {"AskUserQuestion", @question, :submit, %{}},
            {"AskUserQuestion", @question, :allow, %{}},
            {"AskUserQuestion", @question, kept, %{}}
          ] do
        said = Approvals.terminal_decision(tool, input, value, answers)
        assert {tool, value, said} == {tool, value, :invalid}
      end
    end

    defp rule(content, destination) do
      %{
        "type" => "addRules",
        "behavior" => "allow",
        "destination" => destination,
        "rules" => [%{"toolName" => "Bash", "ruleContent" => content}]
      }
    end

    defp asked_in_a_turn(tool, input, suggested) do
      {s, _} = running()
      s = %{s | home: @place.home}

      call = %{
        "subtype" => "can_use_tool",
        "tool_name" => tool,
        "tool_use_id" => "use",
        "input" => input,
        "permission_suggestions" => suggested
      }

      request = %{"type" => "control_request", "request_id" => "r", "request" => call}
      assert {:ok, _, [{:event, card}]} = Claude.native(s, request)
      card
    end
  end

  describe "what an MCP server asks" do
    # As Claude Code sends it.
    @asked %{
      "subtype" => "elicitation",
      "mcp_server_name" => "garden",
      "message" => "Which colour?",
      "mode" => "form",
      "requested_schema" => %{
        "type" => "object",
        "properties" => %{
          "colour" => %{"type" => "string", "title" => "Colour"},
          "bed" => %{"type" => "string"}
        },
        "required" => ["colour"]
      },
      "property_order" => ["colour", "bed"]
    }

    test "is a card, and its answer goes back in the protocol's own words" do
      {s, card} = server_asks(@asked)

      assert {card["kind"], card["title"], card["detail"], card["item_id"]} ==
               {"question", "MCP server garden needs input", "Which colour?", nil}

      # In the order the server gave them.
      assert [%{"id" => "colour", "label" => "Colour", "required" => true}, %{"id" => "bed"}] =
               card["fields"]

      assert {:ok, next, [{:write, packet}, {:event, resolved}]} =
               answered(s, card, "submit", %{"colour" => "pear green"})

      assert resolved == %{"type" => "resolved", "ref" => card["ref"]}
      refute next.stopped

      assert packet == %{
               "type" => "control_response",
               "response" => %{
                 "subtype" => "success",
                 "request_id" => "r",
                 "response" => %{"action" => "accept", "content" => %{"colour" => "pear green"}}
               }
             }

      assert {:ok, next, [{:write, %{"response" => %{"response" => reply}}}, _resolved]} =
               answered(s, card, "deny", %{})

      assert reply == %{"action" => "decline"}
      refute next.stopped

      assert answered(s, card, "submit", %{}) == {:error, :invalid_choice}
    end

    test "by a link, or for a plain yes, is a card without fields" do
      link =
        @asked
        |> Map.drop(["requested_schema", "property_order"])
        |> Map.merge(%{"mode" => "url", "url" => "https://garden.example/in"})

      {s, card} = server_asks(link)
      assert card["detail"] =~ "https://garden.example/in"
      assert {:ok, _s, [{:write, packet}, _resolved]} = answered(s, card, "allow_once", %{})
      assert packet["response"]["response"] == %{"action" => "accept"}

      {s, card} = server_asks(put_in(@asked, ["requested_schema", "properties"], %{}))
      assert {card["kind"], card["fields"]} == {"elicitation", []}
      assert {:ok, _s, [{:write, packet}, _resolved]} = answered(s, card, "allow_once", %{})
      assert packet["response"]["response"] == %{"action" => "accept", "content" => %{}}
    end

    test "in a shape no card can show whole can only be refused, and the turn goes on" do
      odd = put_in(@asked, ["requested_schema", "properties", "colour"], %{"type" => "object"})
      {s, card} = server_asks(odd)
      assert for(choice <- card["choices"], do: choice["kind"]) == ["deny"]
      assert {:ok, _s, [{:write, _packet}, _resolved]} = answered(s, card, "deny", %{})
    end

    test "is settled once Claude Code takes it back" do
      {s, card} = server_asks(@asked)
      taken_back = %{"type" => "control_cancel_request", "request_id" => "r"}

      assert {:ok, s, [{:event, %{"type" => "resolved"} = resolved}]} =
               Claude.native(s, taken_back)

      assert resolved["ref"] == card["ref"]
      assert s.pending == %{}
    end

    defp server_asks(asked) do
      {s, _} = running()
      request = %{"type" => "control_request", "request_id" => "r", "request" => asked}
      assert {:ok, s, [{:event, card}]} = Claude.native(s, request)
      {s, card}
    end

    defp answered(s, card, kind, answers) do
      choice = Enum.find(card["choices"], &(&1["kind"] == kind))["id"]

      Claude.control(s, %{
        "type" => "answer",
        "ref" => card["ref"],
        "choice" => choice,
        "answers" => answers
      })
    end
  end

  test "a saved Claude rule names the requested destination and preserves its exact match" do
    {s, _} = running()

    rule = %{
      "type" => "addRules",
      "behavior" => "allow",
      "destination" => "localSettings",
      "rules" => [%{"toolName" => "Bash", "ruleContent" => "make test"}]
    }

    call = %{
      "subtype" => "can_use_tool",
      "tool_name" => "Bash",
      "tool_use_id" => "t1",
      "input" => %{"command" => "make test"},
      "permission_suggestions" => [
        rule,
        put_in(rule, ["rules"], [%{"toolName" => "Bash", "ruleContent" => "*"}])
      ]
    }

    assert {:ok, _, [{:event, card}]} =
             Claude.native(s, %{
               "type" => "control_request",
               "request_id" => "r",
               "request" => call
             })

    assert [%{"rule" => details} = saved] =
             Enum.filter(card["choices"], &(&1["kind"] == "save_rule"))

    assert details["match"] == "Bash(make test)"

    assert details["destination"] ==
             "This project's local settings, for you only and not shared through git"

    # The engine reads what Claude Code will write from the update it relays.
    assert saved["update"] == rule
    assert details["impact"] =~ "this project" and details["revoke"] =~ "permissions"
    refute Map.has_key?(hd(card["choices"]), "rule")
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
               }},
              {:event, %{"type" => "resolved", "ref" => ref}}
            ]} = Claude.control(s, req)

    # Claude Code confirms no answer, and the step it allows can run for long:
    # the question is settled as its answer goes, and only once.
    assert ref == card["ref"] and s.pending == %{}

    assert payload == %{
             "behavior" => "allow",
             "updatedInput" => call["input"],
             "toolUseID" => "bash1",
             "updatedPermissions" => [rule]
           }

    assert {:ok, _, [{:event, %{"type" => "rejected", "control" => "answer"}}]} =
             Claude.control(s, req)

    result = %{
      "type" => "user",
      "session_id" => id,
      "message" => %{
        "content" => [%{"type" => "tool_result", "tool_use_id" => "bash1", "content" => "ok"}]
      }
    }

    late = %{"type" => "control_cancel_request", "request_id" => "request"}
    assert {:ok, ^s, []} = Claude.native(s, late)
    assert {:ok, _, [{:event, %{"kind" => "tool_result"}}]} = Claude.native(s, result)
  end

  test "a step's result settles a question nobody answered" do
    {s, id} = running()
    ref = card(s, "Bash", %{"command" => "make"})["ref"]
    block = %{"type" => "tool_result", "tool_use_id" => "use-Bash", "content" => "ok"}
    result = %{"type" => "user", "session_id" => id, "message" => %{"content" => [block]}}
    asked = put_in(s.pending[ref], %{ref: ref, id: "req", use_id: "use-Bash", answered: false})

    assert {:ok, %{pending: open}, [{:event, %{"type" => "resolved", "ref" => ^ref}}, _]} =
             Claude.native(asked, result)

    assert open == %{}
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

    assert {:ok, _, [{:write, resp}, _resolved]} = Claude.control(s, req)
    assert get_in(resp, ~w(response response updatedInput answers)) == %{"Which?" => "Blue"}

    assert {:ok, s, [{:event, %{"type" => "resolved"}}]} =
             Claude.native(s, %{"type" => "control_cancel_request", "request_id" => "req"})

    assert {:ok, ^s, [{:event, %{"type" => "rejected", "reason" => "already_resolved"}}]} =
             Claude.control(s, req)

    done = %{s | stage: :done}

    assert {:ok, ^done, [{:event, %{"type" => "rejected", "control" => "answer"}}]} =
             Claude.control(done, req)

    pending = %{"type" => "control_request", "request_id" => "again", "request" => call}
    assert {:ok, s, [{:event, again}]} = Claude.native(s, pending)
    other = %{req | "ref" => again["ref"], "choice" => "not offered"}
    assert {:error, :invalid_choice} = Claude.control(s, other)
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
             over(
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

  test "a forbidden action and a provider retry never masquerade as a Claude sign-out" do
    {s, id} = running()
    retry = %{"type" => "system", "subtype" => "api_retry", "error" => "authentication_failed"}

    assert {:ok, ^s, [{:event, %{"kind" => "progress", "phase" => "retry"}}]} =
             Claude.native(s, retry)

    for {status, code} <- [{401, "signed_out"}, {403, "forbidden"}, {429, "rate_limited"}] do
      diagnostic = %{
        "type" => "assistant",
        "error" => "authentication_failed",
        "api_error_status" => status,
        "message" => %{"content" => [%{"type" => "text", "text" => "private diagnostic"}]}
      }

      assert {:ok, _, [{:event, warning}]} = Claude.native(s, diagnostic)

      assert %{
               "kind" => "warning",
               "status" => "failed",
               "phase" => "final",
               "failure" => "signed_out",
               "vendor_message" => "private diagnostic"
             } = warning

      result = %{
        "type" => "result",
        "subtype" => "success",
        "is_error" => true,
        "session_id" => id,
        "api_error_status" => status,
        "result" => "private diagnostic"
      }

      assert {:ok, %{stage: :done}, [{:event, ended}]} = Claude.native(s, result)

      assert ended == %{
               "type" => "error",
               "code" => code,
               "vendor_message" => "private diagnostic"
             }
    end
  end

  # Claude Code 2.1.353's own frames for an API error with no HTTP status, as
  # captured (`claude_2_1_353_*.jsonl` in the engine's harness fixtures): a
  # synthetic assistant message carrying the tag, then an error result.
  defp api_error(id, tag, words) do
    tagged = %{
      "type" => "assistant",
      "session_id" => id,
      "parent_tool_use_id" => nil,
      "uuid" => "api-error-1",
      "error" => tag,
      "is_api_error_message" => true,
      "message" => %{
        "model" => "<synthetic>",
        "role" => "assistant",
        "content" => [%{"type" => "text", "text" => words}]
      }
    }

    result = %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => true,
      "session_id" => id,
      "api_error_status" => nil,
      "terminal_reason" => "api_error",
      "result" => words
    }

    {tagged, result}
  end

  test "a sign-in failure with no HTTP status ends the turn signed_out, in Claude Code's words" do
    for words <- [
          "Failed to authenticate: OAuth session expired and could not be refreshed",
          "Not logged in · Please run /login"
        ] do
      {s, id} = running()
      {tagged, result} = api_error(id, "authentication_failed", words)
      assert {:ok, s, [{:event, %{"kind" => "warning"}}]} = Claude.native(s, tagged)
      assert {:ok, %{stage: :done}, [{:event, ended}]} = Claude.native(s, result)
      assert ended == %{"type" => "error", "code" => "signed_out", "vendor_message" => words}
    end
  end

  test "an error result Claude Code did not type ends native_error, in its own words" do
    {s, id} = running()
    words = "Claude Code could not finish: the session file is locked"

    result = %{
      "type" => "result",
      "subtype" => "error_during_execution",
      "is_error" => true,
      "session_id" => id,
      "result" => words
    }

    assert {:ok, %{stage: :done}, [{:event, ended}]} = Claude.native(s, result)
    assert ended == %{"type" => "error", "code" => "native_error", "vendor_message" => words}
  end

  test "an ordinary reply after a tagged message clears it, and a stop still ends interrupted" do
    {s, id} = running()
    {tagged, result} = api_error(id, "rate_limit", "Rate limited")
    assert {:ok, tagged_s, _} = Claude.native(s, tagged)

    reply = %{
      "type" => "assistant",
      "session_id" => id,
      "message" => %{"model" => "actual", "content" => [%{"type" => "text", "text" => "Done"}]}
    }

    assert {:ok, cleared, _} = Claude.native(tagged_s, reply)
    untyped = %{"type" => "error", "code" => "native_error", "vendor_message" => "Rate limited"}
    assert {:ok, %{stage: :done}, [{:event, ^untyped}]} = Claude.native(cleared, result)

    assert {:ok, stopping, [{:write, _}]} = Claude.control(tagged_s, %{"type" => "interrupt"})

    assert {:ok, %{stage: :done}, [{:event, %{"type" => "result", "outcome" => "interrupted"}}]} =
             Claude.native(stopping, result)
  end

  test "a send after a failed turn starts with no failure kept" do
    {s, id} = running()
    {tagged, _result} = api_error(id, "authentication_failed", "Not logged in")
    assert {:ok, s, _} = Claude.native(s, tagged)

    assert {:ok, s, _} =
             Claude.control(%{s | stage: :idle}, %{"type" => "send", "text" => "Again"})

    assert s.failure == nil
  end

  test "every tag Claude Code names is one failure word, and a status Fermix has a word for comes first" do
    tags = %{
      "authentication_failed" => :signed_out,
      "oauth_org_not_allowed" => :forbidden,
      "account_on_hold" => :forbidden,
      "billing_error" => :quota,
      "rate_limit" => :rate_limited,
      "overloaded" => :provider_busy,
      "invalid_request" => :native_error,
      "model_not_found" => :model_unavailable,
      "server_error" => :provider_busy,
      "max_output_tokens" => :native_error,
      "cloud_credential_error" => :authentication_required,
      "unknown" => :native_error,
      "a_tag_from_a_later_release" => :native_error
    }

    for {tag, code} <- tags do
      assert Claude.failure(%{"type" => "assistant", "error" => tag}) == {:decided, code}
    end

    assert Claude.failure(%{"type" => "assistant", "message" => %{}}) == {:decided, nil}
    helper = %{"type" => "assistant", "error" => "rate_limit", "parent_tool_use_id" => "t1"}
    assert Claude.failure(helper) == :unchanged
    assert Claude.failure(%{"type" => "result", "api_error_status" => nil}) == :unchanged

    assert Claude.failure(%{"type" => "result", "api_error_status" => 429}) ==
             {:decided, :rate_limited}

    for status <- [400, 404, 500] do
      assert Claude.failure(%{"type" => "result", "api_error_status" => status}) == :unchanged
    end

    assert Claude.failure(%{"type" => "system", "subtype" => "api_retry"}) == :unchanged

    {s, id} = running()
    {tagged, result} = api_error(id, "authentication_failed", "Request not allowed")
    assert {:ok, s, _} = Claude.native(s, tagged)

    assert {:ok, _,
            [{:event, %{"code" => "forbidden", "vendor_message" => "Request not allowed"}}]} =
             Claude.native(s, %{result | "api_error_status" => 403})

    for {tag, status, code} <- [
          {"model_not_found", 404, "model_unavailable"},
          {"server_error", 500, "provider_busy"}
        ] do
      {s, id} = running()
      {tagged, result} = api_error(id, tag, "Refused")
      assert {:ok, s, _} = Claude.native(s, tagged)

      assert {:ok, _, [{:event, %{"code" => ^code, "vendor_message" => "Refused"}}]} =
               Claude.native(s, %{result | "api_error_status" => status})
    end
  end

  test "Claude Code's words reach the engine as one bounded line" do
    {s, id} = running()
    long = "Failed to authenticate:\n\tline two\u0007\u202E " <> String.duplicate("é", 400)
    {tagged, result} = api_error(id, "authentication_failed", long)
    assert {:ok, s, _} = Claude.native(s, tagged)
    assert {:ok, _, [{:event, %{"vendor_message" => line}}]} = Claude.native(s, result)
    assert String.starts_with?(line, "Failed to authenticate: line two ")
    assert byte_size(line) <= 500 and String.valid?(line)
    refute line =~ ~r/[\x00-\x1F\x7F\x{202E}]/u

    {s, id} = running()
    {tagged, result} = api_error(id, "authentication_failed", " \n ")
    assert {:ok, s, _} = Claude.native(s, tagged)
    assert {:ok, _, [{:event, ended}]} = Claude.native(s, %{result | "result" => nil})
    assert ended == %{"type" => "error", "code" => "signed_out"}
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
            ]} = over(s, event)
  end

  test "plan and accept edits are not interchangeable, and interruption uses the control stream" do
    {s, _, init} = opened("plan")

    assert {:error, {:incompatible, "permission mode plan asked, acceptEdits reported"}} =
             Claude.native(
               s,
               put_in(init, ~w(response response current_permission_mode), "acceptEdits")
             )

    {s, _} = running("plan")

    assert {:ok, _, [{:write, %{"request" => %{"subtype" => "interrupt"}}}]} =
             Claude.control(s, %{"type" => "interrupt"})
  end

  defp step(s, id, use_id, tool, input) do
    use = %{"type" => "tool_use", "id" => use_id, "name" => tool, "input" => input}
    message = %{"type" => "assistant", "session_id" => id, "message" => %{"content" => [use]}}
    assert {:ok, s, [{:event, started}]} = Claude.native(s, message)
    {s, started}
  end

  defp result(s, id, use_id, error?) do
    block = %{"type" => "tool_result", "tool_use_id" => use_id, "content" => "ok"}
    content = [Map.put(block, "is_error", error?)]
    message = %{"type" => "user", "session_id" => id, "message" => %{"content" => content}}
    assert {:ok, s, [{:event, final}]} = Claude.native(s, message)
    {s, final}
  end

  test "a compaction shows once, and the summary it carries forward is never the owner's" do
    {s, id} = running()
    boundary = %{"type" => "system", "subtype" => "compact_boundary", "session_id" => id}
    assert {:ok, s, [{:event, %{"kind" => "compaction"}}]} = Claude.native(s, boundary)
    text = "This session is being continued from a previous conversation."

    summary = %{
      "type" => "user",
      "session_id" => id,
      "isCompactSummary" => true,
      "message" => %{"role" => "user", "content" => [%{"type" => "text", "text" => text}]}
    }

    assert {:ok, _, []} = Claude.native(s, summary)
  end

  test "a Bash step names its command when it starts, and its result names the call" do
    {s, id} = running()
    input = %{"command" => "python3 -m unittest -v test_tip", "description" => "Run the tests"}
    {s, started} = step(s, id, "b1", "Bash", input)
    {_, final} = result(s, id, "b1", false)
    assert %{"kind" => "command", "item_id" => "b1", "name" => "Bash"} = started
    assert started["command"] == "python3 -m unittest -v test_tip"
    refute Map.has_key?(started, "text")
    assert started["phase"] == "started" and started["status"] == "running"

    assert final == %{
             "type" => "item",
             "kind" => "tool_result",
             "item_id" => "b1",
             "phase" => "final",
             "status" => "completed"
           }
  end

  # The step shows as running from its start; its card names it by the ID
  # the step's item carries, so an app shows that step waiting instead.
  test "a permission card names the step it gates by the step's item ID" do
    {s, id} = running()
    {s, started} = step(s, id, "toolu_01Orchard", "Bash", %{"command" => "make test"})

    call = %{
      "subtype" => "can_use_tool",
      "tool_name" => "Bash",
      "tool_use_id" => "toolu_01Orchard",
      "input" => %{"command" => "make test"}
    }

    request = %{"type" => "control_request", "request_id" => "req", "request" => call}
    assert {:ok, _, [{:event, card}]} = Claude.native(s, request)
    assert card["item_id"] == started["item_id"]
    assert card["item_id"] == "toolu_01Orchard"

    # A call ID no item could carry names no step.
    long = %{call | "tool_use_id" => String.duplicate("u", 129)}
    request = %{request | "request" => long, "request_id" => "req-2"}
    assert {:ok, _, [{:event, unnamed}]} = Claude.native(s, request)
    assert Map.fetch(unnamed, "item_id") == {:ok, nil}
  end

  # A helper's own steps never come on the live view, so a request made
  # inside a helper names the helper's step: the main agent's call that
  # started it, through any helper that helper started in turn.
  test "a helper's request names the helper's step, and one it cannot trace names none" do
    {s, id} = running()
    task = %{"description" => "Count the rows", "subagent_type" => "count"}
    {s, helper} = step(s, id, "toolu_01Agent", "Agent", task)
    assert helper["kind"] == "subagent"

    inside = fn s, parent, block ->
      frame = %{
        "type" => "assistant",
        "session_id" => id,
        "parent_tool_use_id" => parent,
        "message" => %{"content" => [block]}
      }

      assert {:ok, s, []} = Claude.native(s, frame)
      s
    end

    use = fn use_id, name ->
      %{"type" => "tool_use", "id" => use_id, "name" => name, "input" => %{}}
    end

    s = inside.(s, "toolu_01Agent", use.("toolu_01Inner", "Bash"))
    s = inside.(s, "toolu_01Agent", use.("toolu_01Nested", "Agent"))
    s = inside.(s, "toolu_01Nested", use.("toolu_01Deep", "Bash"))
    s = inside.(s, "toolu_01Gone", use.("toolu_01Lost", "Bash"))

    asked = fn use_id ->
      call = %{
        "subtype" => "can_use_tool",
        "tool_name" => "Bash",
        "tool_use_id" => use_id,
        "input" => %{"command" => "wc -l rows.csv"}
      }

      request = %{
        "type" => "control_request",
        "request_id" => "req-" <> use_id,
        "request" => call
      }

      assert {:ok, _, [{:event, card}]} = Claude.native(s, request)
      Map.fetch!(card, "item_id")
    end

    assert asked.("toolu_01Inner") == "toolu_01Agent"
    assert asked.("toolu_01Deep") == "toolu_01Agent"
    assert asked.("toolu_01Lost") == nil

    # The helper's call ends with its result, and is no longer the helper's.
    ran = %{"type" => "tool_result", "tool_use_id" => "toolu_01Inner", "content" => "40"}
    own = %{"type" => "user", "session_id" => id, "parent_tool_use_id" => "toolu_01Agent"}
    assert {:ok, s, []} = Claude.native(s, Map.put(own, "message", %{"content" => [ran]}))
    refute Map.has_key?(s.helper_calls, "toolu_01Inner")
  end

  test "a call says what it did in the agent's words" do
    {s, id} = running()
    bash = %{"command" => "python3 -m unittest -q", "description" => "Run the tests"}
    {s, started} = step(s, id, "b1", "Bash", bash)
    assert %{"category" => "run", "summary" => "Run the tests"} = started
    {s, read} = step(s, id, "r1", "Read", %{"file_path" => "/project/src/tip.py"})
    assert %{"category" => "read", "summary" => "src/tip.py"} = read
    {s, mcp} = step(s, id, "m1", "mcp__github__list_pulls", %{"state" => "open"})
    assert %{"category" => "mcp", "server" => "github", "summary" => "list_pulls"} = mcp
    {_, plan} = step(s, id, "p1", "ExitPlanMode", %{"plan" => "## Plan\n\n1. Retry"})
    assert %{"kind" => "tool", "category" => "plan", "summary" => "Proposed a plan"} = plan
    refute plan["summary"] =~ "Retry"
    skill = %{"skill" => "update-config", "args" => "allow npm commands"}
    {_, used} = step(s, id, "k1", "Skill", skill)
    assert %{"category" => "other", "summary" => "Used the update-config skill"} = used
    refute used["summary"] =~ "npm"
  end

  test "the agent's todo list arrives as the turn's one checklist, after its call" do
    {s, id} = running()
    todos = [%{"content" => "Fix rounding", "status" => "in_progress", "activeForm" => "Fixing"}]

    use = %{
      "type" => "tool_use",
      "id" => "t1",
      "name" => "TodoWrite",
      "input" => %{"todos" => todos}
    }

    message = %{"type" => "assistant", "session_id" => id, "message" => %{"content" => [use]}}
    assert {:ok, s, [{:event, call}, {:event, checklist}]} = Claude.native(s, message)
    assert %{"kind" => "tool", "item_id" => "t1", "category" => "plan"} = call

    assert %{
             "kind" => "checklist",
             "item_id" => "checklist",
             "phase" => "final",
             "steps" => [%{"text" => "Fix rounding", "state" => "running"}],
             "count" => 1
           } = checklist

    assert {_, %{"kind" => "tool_result", "item_id" => "t1", "status" => "completed"}} =
             result(s, id, "t1", false)
  end

  test "an edit names its file, as history's file change does" do
    {s, id} = running()
    input = %{"file_path" => "/project/src/tip.py", "old_string" => "a", "new_string" => "b"}
    {s, started} = step(s, id, "e1", "Edit", input)
    {_, final} = result(s, id, "e1", true)
    assert %{"kind" => "files", "item_id" => "e1", "name" => "Edit"} = started
    assert started["files"] == ["tip.py"] and started["count"] == 1
    assert %{"kind" => "tool_result", "item_id" => "e1", "status" => "failed"} = final
    refute inspect([started, final]) =~ "/project/src"
  end

  test "a read keeps its name and file, and any result names its call" do
    {s, id} = running()
    {s, started} = step(s, id, "r1", "Read", %{"file_path" => "/project/README.md"})
    assert %{"kind" => "tool", "item_id" => "r1", "name" => "Read", "count" => 1} = started
    assert started["files"] == ["README.md"]
    {_, unknown} = result(s, id, "unknown", false)

    assert unknown == %{
             "type" => "item",
             "kind" => "tool_result",
             "item_id" => "unknown",
             "phase" => "final",
             "status" => "completed"
           }
  end

  defp card(s, tool, input, suggestions \\ []) do
    call = %{
      "subtype" => "can_use_tool",
      "tool_name" => tool,
      "tool_use_id" => "use-" <> tool,
      "input" => input,
      "decision_reason" => "Needs approval",
      "permission_suggestions" => suggestions
    }

    request = %{"type" => "control_request", "request_id" => "req", "request" => call}
    assert {:ok, _, [{:event, card}]} = Claude.native(s, request)
    card
  end

  test "a command card reads as its description over the exact command" do
    {s, _} = running()
    command = "python3 -m unittest -v test_tip"

    described = card(s, "Bash", %{"command" => command, "description" => "Run the tip tests"})
    assert {described["title"], described["detail"]} == {"Run the tip tests", command}

    long = String.duplicate("a", 121)

    for input <- [%{"command" => command}, %{"command" => command, "description" => long}] do
      shown = card(s, "Bash", input)
      assert {shown["title"], shown["detail"]} == {"Run a command", command}
    end

    for odd <- [
          %{"command" => command, "shell" => ["/bin/zsh"]},
          %{"command" => command, "timeout" => "2m"},
          %{"command" => command, "timeout" => 0},
          %{"command" => command, "run_in_background" => "yes"},
          %{"command" => command, "dangerouslyDisableSandbox" => "true"}
        ] do
      raw = card(s, "Bash", odd)
      assert raw["title"] == "Bash"
      assert Jason.decode!(raw["detail"])["input"] == odd
    end
  end

  # What Claude Code commonly sends with a command reads as words, and a
  # request to leave the sandbox comes first, so it is never missed.
  test "a command card says it leaves the sandbox first, then runs in the background or within a time" do
    {s, _} = running()
    command = "make test"

    unsandboxed = card(s, "Bash", %{"command" => command, "dangerouslyDisableSandbox" => true})

    assert {unsandboxed["title"], unsandboxed["detail"]} ==
             {"Run a command", "Asks to run outside the sandbox.\n\nmake test"}

    everything = %{
      "command" => command,
      "description" => "Run the shelf tests",
      "run_in_background" => true,
      "timeout" => 600_000,
      "dangerouslyDisableSandbox" => true
    }

    shown = card(s, "Bash", everything)
    assert shown["title"] == "Run the shelf tests"

    assert shown["detail"] ==
             "Asks to run outside the sandbox.\n\nmake test\n\nRuns in the background.\nTime limit: 10 minutes"

    quiet = %{
      "command" => command,
      "run_in_background" => false,
      "dangerouslyDisableSandbox" => false
    }

    assert card(s, "Bash", quiet)["detail"] == command

    for {ms, words} <- [
          {60_000, "1 minute"},
          {120_000, "2 minutes"},
          {90_000, "90 seconds"},
          {1_000, "1 second"},
          {1_500, "1500 milliseconds"}
        ] do
      timed = card(s, "Bash", %{"command" => command, "timeout" => ms})
      assert timed["detail"] == command <> "\n\nTime limit: " <> words
    end
  end

  test "an edit card shows the path, the old lines and the new lines" do
    {s, _} = running()

    edit = %{
      "file_path" => "/project/src/tip.py",
      "old_string" => "def tip(x):\n    return x",
      "new_string" => "def tip(x):\n    return x * 0.2"
    }

    shown = card(s, "Edit", edit)
    assert {shown["kind"], shown["title"]} == {"edit", "Edit tip.py"}

    assert shown["detail"] ==
             "src/tip.py\n- def tip(x):\n-     return x\n+ def tip(x):\n+     return x * 0.2"

    every = card(s, "Edit", Map.put(edit, "replace_all", true))
    assert String.ends_with?(every["detail"], "\n+     return x * 0.2\nReplace every match")

    multi = %{
      "file_path" => "/project/a.txt",
      "edits" => [
        %{"old_string" => "one", "new_string" => "1"},
        %{"old_string" => "two", "new_string" => "2", "replace_all" => true}
      ]
    }

    shown = card(s, "MultiEdit", multi)
    assert shown["title"] == "Edit a.txt"
    assert shown["detail"] == "a.txt\n- one\n+ 1\n\n- two\n+ 2\nReplace every match"
  end

  test "a write card shows the path and the whole content, and an odd shape stays raw" do
    {s, _} = running()
    write = card(s, "Write", %{"file_path" => "/project/notes.md", "content" => "# Notes\nHi\n"})

    assert {write["title"], write["detail"]} == {"Write notes.md", "notes.md\n\n# Notes\nHi\n"}

    notebook =
      card(s, "NotebookEdit", %{"notebook_path" => "/p/a.ipynb", "new_source" => "x = 1"})

    assert {notebook["title"], notebook["detail"]} == {"Edit a.ipynb", "/p/a.ipynb\n+ x = 1"}

    # A path outside the folder stays whole, the owner's home written as ~.
    homed = %{s | home: "/Users/reader"}
    settings = %{"file_path" => "/Users/reader/.claude/settings.json", "content" => "{}"}
    outside = card(homed, "Write", settings)
    assert outside["detail"] == "~/.claude/settings.json\n\n{}"

    odd = %{"file_path" => "/project/notes.md", "content" => 42}
    raw = card(s, "Write", odd)
    assert raw["title"] == "Write"
    assert %{"tool" => "Write", "input" => ^odd} = Jason.decode!(raw["detail"])
  end

  test "a skill card names the skill and shows its arguments as words, never raw JSON" do
    {s, _} = running()
    asked = %{"skill" => "update-config", "args" => "allow npm commands in this project"}
    shown = card(s, "Skill", asked)

    assert {shown["kind"], shown["title"], shown["detail"]} ==
             {"tool", "Use the update-config skill", "allow npm commands in this project"}

    bare = card(s, "Skill", %{"skill" => "pdf"})
    assert {bare["title"], bare["detail"]} == {"Use the pdf skill", "No arguments."}

    for odd <- [
          Map.put(asked, "model", %{"name" => "orchard-large"}),
          %{"skill" => String.duplicate("s", 121)},
          %{"skill" => "pdf", "args" => 7}
        ] do
      raw = card(s, "Skill", odd)
      assert raw["title"] == "Skill"
      assert Jason.decode!(raw["detail"])["input"] == odd
    end
  end

  test "a web fetch, a web search and a read show as words, and an odd shape stays raw" do
    {s, _} = running()
    url = "https://docs.fixture.example/harvest?page=2"
    fetch = card(s, "WebFetch", %{"url" => url, "prompt" => "Summarize the retry rules"})

    assert {fetch["title"], fetch["detail"]} ==
             {"Fetch docs.fixture.example", url <> "\n\nSummarize the retry rules"}

    search = card(s, "WebSearch", %{"query" => "orchard retry bounds"})
    assert {search["title"], search["detail"]} == {"Search the web", "orchard retry bounds"}

    read = card(s, "Read", %{"file_path" => "/elsewhere/notes/plan.txt"})
    assert {read["title"], read["detail"]} == {"Read plan.txt", "/elsewhere/notes/plan.txt"}
    inside = card(s, "Read", %{"file_path" => "/project/.claude/settings.local.json"})
    assert inside["detail"] == ".claude/settings.local.json"

    for {tool, odd} <- [
          {"WebFetch", %{"url" => "not a link", "prompt" => "Read it"}},
          {"WebSearch", %{"query" => "orchard", "allowed_domains" => "fixture.example"}},
          {"WebSearch", %{"query" => "orchard", "region" => ["fixture"]}},
          {"Read", %{"file_path" => "/elsewhere/plan.txt", "offset" => 0}},
          {"Read", %{"file_path" => "/elsewhere/plan.pdf", "offset" => 4, "pages" => "1-2"}},
          {"Read", %{"file_path" => "/elsewhere/plan.txt", "encoding" => "a\nb"}}
        ] do
      raw = card(s, tool, odd)
      assert raw["title"] == tool
      assert Jason.decode!(raw["detail"])["input"] == odd
    end
  end

  test "a partial read, a file search, a text search and a filtered web search read as words" do
    {s, _} = running()
    path = "/project/lib/shelf.ex"

    for {part, line} <- [
          {%{"offset" => 40, "limit" => 20}, "Lines 40–59"},
          {%{"offset" => 40}, "From line 40"},
          {%{"limit" => 20}, "Lines 1–20"},
          {%{"pages" => "1-5"}, "Pages 1-5"}
        ] do
      read = card(s, "Read", Map.put(part, "file_path", path))
      assert {read["title"], read["detail"]} == {"Read shelf.ex", "lib/shelf.ex\n" <> line}
    end

    glob = card(s, "Glob", %{"pattern" => "**/*.ex", "path" => "/project/lib"})
    assert {glob["title"], glob["detail"]} == {"Find files matching **/*.ex", "In lib"}
    here = card(s, "Glob", %{"pattern" => "*.md"})

    assert {here["title"], here["detail"]} ==
             {"Find files matching *.md", "In the current folder"}

    grep = card(s, "Grep", %{"pattern" => "def shelve", "path" => "/project", "glob" => "*.ex"})
    assert grep["title"] == "Search for def shelve"
    assert grep["detail"] == "In .\nFiles matching *.ex"
    plain = card(s, "Grep", %{"pattern" => "TODO"})
    assert {plain["title"], plain["detail"]} == {"Search for TODO", "In the current folder"}

    filtered = %{
      "query" => "shelf retry bounds",
      "allowed_domains" => ["docs.fixture.example", "fixture.example"],
      "blocked_domains" => ["ads.fixture.example"]
    }

    search = card(s, "WebSearch", filtered)

    assert search["detail"] ==
             "shelf retry bounds\nOnly from: docs.fixture.example, fixture.example\nNever from: ads.fixture.example"

    for {tool, odd} <- [
          {"Glob", %{"pattern" => "*.ex", "depth" => [2]}},
          {"Glob", %{"pattern" => "a\nb"}},
          {"Grep", %{"pattern" => "TODO", "output_mode" => String.duplicate("c", 201)}},
          {"Grep", %{"pattern" => String.duplicate("x", 121)}}
        ] do
      raw = card(s, tool, odd)
      assert raw["title"] == tool
      assert Jason.decode!(raw["detail"])["input"] == odd
    end
  end

  # Claude Code adds fields to its tools between one release and the next: a
  # web search gained `mode`. A plain one is a line under the words the card
  # has, so a new release never turns a card back into JSON or hides a field.
  test "a field a card has no words for is a line of its own" do
    {s, _} = running()
    url = "https://docs.fixture.example/harvest"

    for {tool, input, title, detail} <- [
          {"WebSearch", %{"query" => "orchard bounds", "mode" => "standard"}, "Search the web",
           "orchard bounds\nmode: standard"},
          {"WebFetch", %{"url" => url, "prompt" => "Read it", "offset" => 4000},
           "Fetch docs.fixture.example", url <> "\n\nRead it\n\noffset: 4000"},
          {"Bash", %{"command" => "make test", "timeout" => 60_000, "shell" => "/bin/zsh"},
           "Run a command", "make test\n\nTime limit: 1 minute\nshell: /bin/zsh"},
          {"Skill", %{"skill" => "pdf", "model" => "orchard-large"}, "Use the pdf skill",
           "No arguments.\nmodel: orchard-large"},
          {"Read", %{"file_path" => "/project/plan.txt", "encoding" => "latin1"}, "Read plan.txt",
           "plan.txt\nencoding: latin1"},
          {"Glob", %{"pattern" => "*.ex", "depth" => 2}, "Find files matching *.ex",
           "In the current folder\ndepth: 2"},
          {"Glob", %{"pattern" => "*.ex", "sort" => nil}, "Find files matching *.ex",
           "In the current folder\nsort: null"},
          {"Grep", %{"pattern" => "TODO", "output_mode" => "content", "-i" => true},
           "Search for TODO", "In the current folder\n-i: true\noutput_mode: content"}
        ] do
      shown = card(s, tool, input)
      assert {shown["title"], shown["detail"]} == {title, detail}
    end
  end

  test "a turn stopped on request ends interrupted, and only a stop makes an error result one" do
    {s, id} = running()

    aborted = %{
      "type" => "result",
      "subtype" => "error_during_execution",
      "is_error" => true,
      "terminal_reason" => "aborted_tools",
      "session_id" => id
    }

    outcome = fn s, result ->
      assert {:ok, %{stage: :done}, [{:event, %{"type" => "result", "outcome" => word}}]} =
               Claude.native(s, result)

      word
    end

    assert {:ok, %{stage: :done}, [{:event, %{"type" => "error", "code" => "native_error"}}]} =
             Claude.native(s, aborted)

    assert {:ok, stopping, [{:write, _}]} = Claude.control(s, %{"type" => "interrupt"})
    assert outcome.(stopping, aborted) == "interrupted"
    success = %{aborted | "subtype" => "success", "is_error" => false}
    assert outcome.(stopping, success) == "completed"

    call = %{
      "subtype" => "can_use_tool",
      "tool_name" => "Bash",
      "tool_use_id" => "b1",
      "input" => %{"command" => "make test"}
    }

    request = %{"type" => "control_request", "request_id" => "req", "request" => call}
    assert {:ok, asking, [{:event, card}]} = Claude.native(s, request)
    cancel = Enum.find(card["choices"], &(&1["kind"] == "cancel"))

    answer = %{
      "type" => "answer",
      "ref" => card["ref"],
      "choice" => cancel["id"],
      "answers" => %{}
    }

    assert {:ok, denied, [{:write, reply}, _resolved]} = Claude.control(asking, answer)
    assert get_in(reply, ~w(response response interrupt)) == true
    assert outcome.(denied, aborted) == "interrupted"

    # Claude Code records a denial as a person's only when it is told so.
    deny = Enum.find(card["choices"], &(&1["kind"] == "deny"))

    assert {:ok, _, [{:write, alone}, _resolved]} =
             Claude.control(asking, %{answer | "choice" => deny["id"]})

    for {sent, stops?} <- [{reply, true}, {alone, false}] do
      assert %{
               "behavior" => "deny",
               "decisionClassification" => "user_reject",
               "interrupt" => ^stops?
             } = get_in(sent, ~w(response response))
    end
  end

  # The same words reach the agent from either no, the one that ends the turn among them.
  test "a no says that the owner declined, or that nobody was there to be asked" do
    {s, _id} = running()

    call = %{
      "subtype" => "can_use_tool",
      "tool_name" => "Bash",
      "tool_use_id" => "b1",
      "input" => %{"command" => "make test"}
    }

    request = %{"type" => "control_request", "request_id" => "req", "request" => call}
    assert {:ok, asking, [{:event, card}]} = Claude.native(s, request)
    answer = %{"type" => "answer", "ref" => card["ref"], "answers" => %{}}

    for kind <- ~w(deny cancel),
        {who, said} <- [
          {%{}, "The owner declined."},
          {%{"by" => "nobody"}, "Nobody is there to answer, so this was not allowed."}
        ] do
      %{"id" => id} = Enum.find(card["choices"], &(&1["kind"] == kind))
      no = answer |> Map.put("choice", id) |> Map.merge(who)
      assert {:ok, _s, [{:write, sent}, {:event, resolved}]} = Claude.control(asking, no)
      assert resolved == %{"type" => "resolved", "ref" => card["ref"]}

      assert get_in(sent, ~w(response response)) == %{
               "behavior" => "deny",
               "message" => said,
               "interrupt" => kind == "cancel",
               "decisionClassification" => "user_reject",
               "toolUseID" => "b1"
             }
    end
  end

  # The answer also allows this whole call, which can hold more than the rule
  # names, such as other commands chained to it.
  test "a saved rule says it allows the call too, and in plain words where it applies" do
    {s, _} = running()

    shown =
      for dst <- ~w(localSettings projectSettings userSettings session) do
        rule = %{
          "type" => "addRules",
          "behavior" => "allow",
          "destination" => dst,
          "rules" => [%{"toolName" => "Bash", "ruleContent" => "make test"}]
        }

        Enum.at(card(s, "Bash", %{"command" => "make test"}, [rule])["choices"], 1)
      end

    assert Enum.map(shown, & &1["label"]) == [
             "Allow this, and always allow make test in this project",
             "Allow this, and always allow make test in this project for everyone",
             "Allow this, and always allow make test in all your projects",
             "Allow this, and allow make test for this session"
           ]

    # The app shows where a saved rule goes as given, naming the computer itself.
    assert Enum.map(shown, & &1["rule"]["destination"]) == [
             "This project's local settings, for you only and not shared through git",
             "This project's shared settings, which reach everyone who works in it",
             "Your Claude Code settings, for every project",
             nil
           ]
  end

  # A saved rule has a step of its own that shows it whole, so its label can
  # be cut; a session's rule has none, so its label is all the owner reads.
  test "a long rule is cut in a saved rule's label only, and kept whole in the rule" do
    {s, _} = running()
    long = "cd /srv/app &&\n  make " <> String.duplicate("é", 200)

    [saved, session] =
      for dst <- ~w(localSettings session) do
        rule = %{
          "type" => "addRules",
          "behavior" => "allow",
          "destination" => dst,
          "rules" => [%{"toolName" => "Bash", "ruleContent" => long}]
        }

        Enum.at(card(s, "Bash", %{"command" => long}, [rule])["choices"], 1)
      end

    cut = "cd /srv/app && make " <> String.duplicate("é", 59) <> "…"
    assert String.length(cut) == 80
    assert saved["label"] == "Allow this, and always allow #{cut} in this project"
    assert saved["rule"]["match"] == "Bash(#{long})"
    assert session["label"] == "Allow this, and allow #{long} for this session"
  end

  # Claude Code starts a helper in the background unless the model asks
  # otherwise, answers the call at once and reports on it later.
  defp helper(id, task, extra \\ %{}) do
    Map.merge(
      %{
        "type" => "system",
        "subtype" => "task_started",
        "session_id" => id,
        "task_id" => task,
        "tool_use_id" => "use-" <> task,
        "task_type" => "local_agent",
        "is_backgrounded" => true,
        "spawn_depth" => 1
      },
      extra
    )
  end

  # Which steps can be stopped by themselves the engine hears with these
  # (`FermixCoding.ClaudeStopStepTest`).
  defp task(s, frame) do
    with {:ok, s, told} <- Claude.native(s, frame),
         do: {:ok, s, Enum.reject(told, &match?({:event, %{"type" => "stoppable"}}, &1))}
  end

  defp reported(id, task),
    do: %{
      "type" => "system",
      "subtype" => "task_notification",
      "session_id" => id,
      "task_id" => task,
      "status" => "completed"
    }

  defp answered(id, output, extra \\ %{}) do
    Map.merge(
      %{
        "type" => "result",
        "subtype" => "success",
        "is_error" => false,
        "session_id" => id,
        "queued_turn_count" => 0,
        "usage" => %{"input_tokens" => 10, "output_tokens" => output}
      },
      extra
    )
  end

  defp follow_up(id),
    do: %{
      "type" => "system",
      "subtype" => "init",
      "cwd" => "/project",
      "session_id" => id,
      "permissionMode" => "default",
      "model" => "actual"
    }

  test "a turn held for a follow-up Claude never starts ends at its bound, completed" do
    {s, id} = running()
    assert {:ok, s, []} = task(s, helper(id, "h1"))
    assert {:ok, held, [{:after, ms, expiry}]} = Claude.native(s, answered(id, 30))
    assert ms >= 60_000

    assert {:ok, %{stage: :done}, [_, {:event, %{"type" => "result", "outcome" => "completed"}}]} =
             Claude.control(held, expiry)

    assert {:ok, resumed, []} = Claude.native(held, follow_up(id))
    assert {:ok, ^resumed, []} = Claude.control(resumed, expiry)
  end

  test "a turn that started a helper ends once Claude has answered the helper's report" do
    {s, id} = running()
    assert {:ok, s, []} = task(s, helper(id, "h1"))
    assert {:ok, s, [{:after, _, _}]} = Claude.native(s, answered(id, 30))
    assert {:ok, s, []} = task(s, reported(id, "h1"))
    assert {:ok, s, []} = Claude.native(s, follow_up(id))

    assert {:ok, %{stage: :idle},
            [
              {:event, %{"kind" => "usage", "input" => 20, "output" => 34}},
              {:event, %{"type" => "result", "outcome" => "completed", "idle" => true}}
            ]} = over(s, answered(id, 4))
  end

  test "a report Claude has queued holds the turn, and one it took in during the turn does not" do
    {s, id} = running()

    assert {:ok, s, [{:after, _, _}]} =
             Claude.native(s, answered(id, 30, %{"queued_turn_count" => 1}))

    assert {:ok, s, []} = Claude.native(s, follow_up(id))
    assert {:ok, %{stage: :idle}, [_, {:event, _}]} = over(s, answered(id, 4))

    {s, id} = running()
    assert {:ok, s, []} = task(s, helper(id, "h1"))
    assert {:ok, s, []} = task(s, reported(id, "h1"))

    assert {:ok, %{stage: :idle}, [_, {:event, _}]} = over(s, answered(id, 30))
  end

  test "a helper can ask, and be answered, while the turn waits on it" do
    {s, id} = running()
    assert {:ok, s, []} = task(s, helper(id, "h1"))
    assert {:ok, s, [{:after, _, _}]} = Claude.native(s, answered(id, 30))

    call = %{
      "subtype" => "can_use_tool",
      "tool_name" => "Bash",
      "tool_use_id" => "b9",
      "input" => %{"command" => "ls"}
    }

    request = %{"type" => "control_request", "request_id" => "req", "request" => call}
    assert {:ok, asking, [{:event, card}]} = Claude.native(s, request)
    allow = Enum.find(card["choices"], &(&1["kind"] == "allow_once"))

    answer = %{
      "type" => "answer",
      "ref" => card["ref"],
      "choice" => allow["id"],
      "answers" => %{}
    }

    ref = card["ref"]

    assert {:ok, s, [{:write, %{"type" => "control_response"}}, {:event, settled}]} =
             Claude.control(asking, answer)

    assert %{"type" => "resolved", "ref" => ^ref} = settled
    ran = %{"type" => "tool_result", "tool_use_id" => "b9", "content" => "a.txt"}
    own = %{"type" => "user", "parent_tool_use_id" => "use-h1", "session_id" => id}
    own = Map.put(own, "message", %{"content" => [ran]})
    assert {:ok, ^s, []} = Claude.native(s, own)

    # Its result settles a question nobody answered.
    assert {:ok, s, [{:event, %{"type" => "resolved", "ref" => ^ref}}]} =
             Claude.native(asking, own)

    assert s.pending == %{}
  end

  test "a plan the owner lets go on leaves plan mode, so Claude's follow-up stays in the turn" do
    for {kind, outcome, told} <- [{"allow_once", :ok, 1}, {"deny", :error, 0}] do
      {s, id} = running("plan")
      assert {:ok, s, []} = task(s, helper(id, "h1"))

      call = %{
        "subtype" => "can_use_tool",
        "tool_name" => "ExitPlanMode",
        "tool_use_id" => "use-plan",
        "input" => %{"plan" => "Write the file"}
      }

      request = %{"type" => "control_request", "request_id" => "req", "request" => call}
      assert {:ok, asking, [{:event, card}]} = Claude.native(s, request)
      choice = Enum.find(card["choices"], &(&1["kind"] == kind))

      answer = %{
        "type" => "answer",
        "ref" => card["ref"],
        "choice" => choice["id"],
        "answers" => %{}
      }

      assert {:ok, s, [{:write, _} | events]} = Claude.control(asking, answer)
      assert Enum.count(events, &match?({:event, %{"type" => "permitted"}}, &1)) == told
      assert {:ok, s, [{:after, _, _}]} = Claude.native(s, answered(id, 30))
      assert {:ok, s, []} = task(s, reported(id, "h1"))
      assert elem(Claude.native(s, follow_up(id)), 0) == outcome
    end
  end

  test "a plan Claude asks to start shows as the plan itself, approved or denied" do
    plan = "## Plan\n\n1. Read `lib/a.ex`\n2. Add a \"retry\" step\n"
    mode = %{"type" => "setMode", "mode" => "acceptEdits", "destination" => "session"}

    for input <- [%{"plan" => plan}, %{"plan" => plan, "planFilePath" => "/p/plan.md"}] do
      {s, _} = running("plan")

      call = %{
        "subtype" => "can_use_tool",
        "tool_name" => "ExitPlanMode",
        "tool_use_id" => "use-plan",
        "input" => input,
        "permission_suggestions" => [mode],
        "requires_user_interaction" => true
      }

      request = %{"type" => "control_request", "request_id" => "req", "request" => call}
      assert {:ok, _, [{:event, card}]} = Claude.native(s, request)
      assert %{"kind" => "plan", "title" => "Review the plan", "detail" => ^plan} = card
      assert card["item_id"] == "use-plan"

      assert Enum.map(card["choices"], &{&1["kind"], &1["label"]}) ==
               [
                 {"allow_once", "Approve plan"},
                 {"deny", "Keep planning"},
                 {"cancel", "Deny and stop"}
               ]
    end
  end

  test "a plan that asks for more than the plan shows every part of the request" do
    {s, _} = running("plan")

    for input <- [
          %{"plan" => "Go", "allowedPrompts" => [%{"tool" => "Bash", "prompt" => "run tests"}]},
          %{"plan" => " \n"}
        ] do
      call = %{
        "subtype" => "can_use_tool",
        "tool_name" => "ExitPlanMode",
        "tool_use_id" => "use-plan",
        "input" => input
      }

      request = %{"type" => "control_request", "request_id" => "req", "request" => call}
      assert {:ok, _, [{:event, card}]} = Claude.native(s, request)
      assert card["title"] == "ExitPlanMode"
      assert Jason.decode!(card["detail"])["input"] == input
    end
  end

  test "only a background helper of the main agent holds the turn" do
    for extra <- [
          %{"is_backgrounded" => false},
          %{"spawn_depth" => 2},
          %{"task_type" => "local_bash"}
        ] do
      {s, id} = running()
      assert {:ok, s, []} = task(s, helper(id, "h1", extra))
      assert {:ok, %{stage: :done}, [_, {:event, _}]} = Claude.native(s, answered(id, 30))
    end
  end

  test "a stop, a failure or the follow-up bound ends the turn though a helper still runs" do
    {s, id} = running()
    assert {:ok, s, []} = task(s, helper(id, "h1"))
    assert {:ok, stopping, [{:write, _}]} = Claude.control(s, %{"type" => "interrupt"})

    assert {:ok, %{stage: :done}, [_, {:event, %{"outcome" => "completed"}}]} =
             Claude.native(stopping, answered(id, 30))

    failed = answered(id, 30, %{"subtype" => "error_max_turns", "is_error" => true})

    assert {:ok, %{stage: :done}, [{:event, %{"type" => "error", "code" => "native_error"}}]} =
             Claude.native(s, failed)

    queued = answered(id, 1, %{"queued_turn_count" => 1})

    held =
      Enum.reduce(1..8, s, fn _, s ->
        assert {:ok, s, [{:after, _, _}]} = Claude.native(s, queued)
        assert {:ok, s, []} = Claude.native(s, follow_up(id))
        s
      end)

    assert {:ok, %{stage: :done}, [{:event, %{"output" => 9}}, {:event, _}]} =
             Claude.native(held, queued)

    assert {:error, {:unexpected_turn, "init in stage running"}} = Claude.native(s, follow_up(id))
  end

  # What Claude Code says of a message it was sent, by the message's own ID.
  defp lifecycle(id, uuid, state),
    do: %{
      "type" => "command_lifecycle",
      "session_id" => id,
      "command_uuid" => uuid,
      "state" => state
    }

  @steer %{"type" => "steer", "ref" => "s1", "text" => "Also check the log"}
  @accepted {:event, %{"type" => "accepted", "control" => "steer", "ref" => "s1"}}
  @queued {:event, %{"type" => "queued", "control" => "steer", "ref" => "s1"}}
  @not_steerable {:event,
                  %{
                    "type" => "rejected",
                    "control" => "steer",
                    "reason" => "not_steerable",
                    "ref" => "s1"
                  }}

  # The same words of steer `ref`.
  defp of({:event, event}, ref), do: {:event, %{event | "ref" => ref}}

  # A running turn whose CLI says when the agent has a message.
  defp telling do
    {s, id} = running()
    assert {:ok, s, []} = Claude.native(s, lifecycle(id, s.turn, "started"))
    {s, id}
  end

  # The same with a steer written and not yet read.
  defp steering do
    {s, id} = telling()
    assert {:ok, s, [{:write, user}]} = Claude.control(s, @steer)
    {s, id, user["uuid"]}
  end

  test "a steer is a message of its own, taken only once Claude Code says the agent has it" do
    {s, id} = telling()
    assert {:ok, s, [{:write, user}]} = Claude.control(s, @steer)

    assert %{
             "type" => "user",
             "uuid" => uuid,
             "message" => %{
               "role" => "user",
               "content" => [%{"type" => "text", "text" => "Also check the log"}]
             },
             "parent_tool_use_id" => nil,
             "origin" => %{"kind" => "human"}
           } = user

    assert uuid != s.turn

    # Queued is held, not read, and is said once. Another message's says nothing
    # of this one.
    assert {:ok, ^s, []} = Claude.native(s, lifecycle(id, Driver.uuid(), "queued"))
    assert {:ok, s, [@queued]} = Claude.native(s, lifecycle(id, uuid, "queued"))
    assert {:ok, ^s, []} = Claude.native(s, lifecycle(id, uuid, "queued"))
    assert {:ok, ^s, []} = Claude.native(s, lifecycle(id, Driver.uuid(), "started"))

    turn = s.turn

    assert {:ok, %{turn: ^turn} = s, [@accepted]} =
             Claude.native(s, lifecycle(id, uuid, "started"))

    assert {:ok, s, []} = Claude.native(s, lifecycle(id, uuid, "queued"))
    assert {:ok, s, []} = Claude.native(s, lifecycle(id, uuid, "completed"))
    assert {:ok, %{stage: :idle}, _} = over(s, answered(id, 30))

    # The next one is said to be held on its own account.
    assert {:ok, s, [{:write, %{"uuid" => next}}]} = Claude.control(s, @steer)
    assert {:ok, _, [@queued]} = Claude.native(s, lifecycle(id, next, "queued"))
  end

  test "several steers are held at once, and each is said to be held and read by its own name" do
    {s, id} = telling()
    turn = s.turn

    {s, ids} =
      Enum.reduce(1..8, {s, %{}}, fn n, {s, ids} ->
        ref = "s#{n}"
        assert {:ok, s, [{:write, user}]} = Claude.control(s, %{@steer | "ref" => ref})
        {s, Map.put(ids, ref, user["uuid"])}
      end)

    assert ids |> Map.values() |> Enum.uniq() |> length() == 8
    ninth = of(@not_steerable, "s9")
    assert {:ok, ^s, [^ninth]} = Claude.control(s, %{@steer | "ref" => "s9"})

    # Claude Code says it holds the second before the first, and reads both
    # after one step.
    held = of(@queued, "s2")
    assert {:ok, s, [^held]} = Claude.native(s, lifecycle(id, ids["s2"], "queued"))
    assert {:ok, s, [@queued]} = Claude.native(s, lifecycle(id, ids["s1"], "queued"))
    assert {:ok, s, [@accepted]} = Claude.native(s, lifecycle(id, ids["s1"], "started"))
    second = of(@accepted, "s2")
    assert {:ok, s, [^second]} = Claude.native(s, lifecycle(id, ids["s2"], "started"))
    assert s.turn == turn

    # One read, or withdrawn, leaves room for another.
    third = of(@not_steerable, "s3")
    assert {:ok, s, [^third]} = Claude.native(s, lifecycle(id, ids["s3"], "cancelled"))
    assert {:ok, _, [{:write, _}]} = Claude.control(s, %{@steer | "ref" => "s9"})
  end

  test "steers the turn ended before reading open one further turn, named by the last of them" do
    # Claude Code runs the prompts that wait as one turn, whose row in its
    # transcript has the ID of the last. It repeats each as it takes it.
    for order <- [:started_first, :init_first], ends <- [:reply, :exit] do
      {s, id, first} = steering()
      assert {:ok, s, [{:write, user}]} = Claude.control(s, %{@steer | "ref" => "s2"})
      last = user["uuid"]
      ended = answered(id, 30, %{"queued_turn_count" => 2})
      assert {:ok, s, [{:after, _, _}]} = Claude.native(s, ended)

      reads = [
        lifecycle(id, first, "started"),
        repeated(id, first, user["message"]["content"]),
        lifecycle(id, last, "started")
      ]

      quiet = if order == :init_first, do: [follow_up(id) | reads], else: reads

      s =
        Enum.reduce(quiet, s, fn frame, s ->
          assert {:ok, s, []} = Claude.native(s, frame)
          s
        end)

      opened = {:event, %{"type" => "started", "native_turn" => last, "model" => "actual"}}
      second = of(@accepted, "s2")

      # What comes next says that those were all.
      told =
        cond do
          ends == :exit -> Claude.exited(s)
          order == :init_first -> Claude.native(s, claude_text(id))
          true -> Claude.native(s, follow_up(id))
        end

      assert {:ok, s, [^opened, @accepted, ^second | _]} = told
      assert s.turn == last
    end
  end

  test "a stop, or a hold that runs out, first says which steers the agent has" do
    for ends <- [:stop, :hold] do
      {s, id, first} = steering()
      assert {:ok, s, [{:write, user}]} = Claude.control(s, %{@steer | "ref" => "s2"})
      ended = answered(id, 30, %{"queued_turn_count" => 2})
      assert {:ok, s, [{:after, _, expiry}]} = Claude.native(s, ended)
      last = user["uuid"]

      s =
        Enum.reduce([first, last], s, fn uuid, s ->
          assert {:ok, s, []} = Claude.native(s, lifecycle(id, uuid, "started"))
          s
        end)

      opened = {:event, %{"type" => "started", "native_turn" => last, "model" => "actual"}}
      second = of(@accepted, "s2")

      # What ends no turn leaves them to the next frame, which says that those
      # were all: a third could still be on its way.
      for quiet <- [
            %{"type" => "hold_expired", "held" => 9},
            %{"type" => "tool_answer", "ref" => "gone", "text" => "Late.", "error" => false}
          ],
          do: assert({:ok, ^s, []} = Claude.control(s, quiet))

      if ends == :stop do
        assert {:ok, s, [^opened, @accepted, ^second, {:write, asked}]} =
                 Claude.control(s, %{"type" => "interrupt"})

        assert %{"request" => %{"subtype" => "interrupt"}} = asked
        # Each is said once.
        assert {:ok, _, []} = Claude.native(s, follow_up(id))
      else
        assert {:ok, %{stage: :done},
                [
                  ^opened,
                  @accepted,
                  ^second,
                  {:event, %{"kind" => "usage"}},
                  {:event, %{"type" => "result", "outcome" => "completed"}}
                ]} = Claude.control(s, expiry)
      end
    end
  end

  test "a CLI that never said when it took its first message is not steered" do
    {s, id} = running()
    assert {:ok, ^s, [@not_steerable]} = Claude.control(s, @steer)
    assert {:ok, ^s, []} = Claude.native(s, lifecycle(id, Driver.uuid(), "started"))
    assert {:ok, ^s, [@not_steerable]} = Claude.control(s, @steer)

    # What it said in one turn holds for the process's next.
    assert {:ok, s, []} = Claude.native(s, lifecycle(id, s.turn, "queued"))
    assert {:ok, idle, _} = over(s, answered(id, 30))
    assert {:ok, next, _} = Claude.control(idle, %{"type" => "send", "text" => "Again"})
    assert {:ok, next, _} = Claude.native(next, follow_up(id))
    assert {:ok, _, [{:write, _}]} = Claude.control(next, @steer)
  end

  test "a steer with no turn to take it is refused, and one that raced its turn's end says nothing" do
    {s, _id, init} = opened("manual")
    assert {:ok, bound, _} = Claude.native(s, init)
    assert {:ok, ^bound, [@not_steerable]} = Claude.control(bound, @steer)
    assert {:ok, sent, _} = Claude.control(bound, %{"type" => "send", "text" => "Go"})
    assert {:ok, ^sent, [@not_steerable]} = Claude.control(sent, @steer)

    {s, id} = telling()
    assert {:ok, stopping, _} = Claude.control(s, %{"type" => "interrupt"})
    assert {:ok, ^stopping, [@not_steerable]} = Claude.control(stopping, @steer)

    # The end of its turn answered it, and a session at rest stays quiet.
    assert {:ok, idle, _} = over(s, answered(id, 30))
    assert {:ok, ^idle, []} = Claude.control(idle, @steer)
    assert {:ok, done, _} = Claude.native(stopping, answered(id, 30))
    assert {:ok, ^done, []} = Claude.control(done, @steer)
  end

  test "a steer Claude Code withdrew is refused" do
    {s, id, uuid} = steering()
    assert {:ok, s, [@queued]} = Claude.native(s, lifecycle(id, uuid, "queued"))
    assert {:ok, s, [@not_steerable]} = Claude.native(s, lifecycle(id, uuid, "cancelled"))
    assert {:ok, ^s, []} = Claude.native(s, lifecycle(id, uuid, "queued"))
    assert {:ok, %{stage: :idle}, _} = over(s, answered(id, 30))
  end

  test "a steer the turn ended before reading runs as a further turn, still this one" do
    # Claude Code counts it as queued, or has not read it from its input yet;
    # and it says the agent has it before or after the further turn's init.
    for queued <- [0, 1], order <- [:started_first, :init_first] do
      {s, id, uuid} = steering()

      assert {:ok, %{stage: :held} = held, [{:after, _, _}]} =
               Claude.native(s, answered(id, 30, %{"queued_turn_count" => queued}))

      # History opens a turn at a message that started one, so the live view
      # names what follows by it too, and the engine keeps the newest.
      opened = {:event, %{"type" => "started", "native_turn" => uuid, "model" => "actual"}}
      started = lifecycle(id, uuid, "started")

      s =
        case order do
          :started_first ->
            assert {:ok, s, []} = Claude.native(held, started)
            assert {:ok, s, [^opened, @accepted]} = Claude.native(s, follow_up(id))
            s

          :init_first ->
            assert {:ok, s, []} = Claude.native(held, follow_up(id))
            assert {:ok, s, []} = Claude.native(s, started)
            reply = claude_text(id)
            assert {:ok, s, [^opened, @accepted, {:event, _}]} = Claude.native(s, reply)
            s
        end

      assert s.turn == uuid

      assert {:ok, %{stage: :idle},
              [
                {:event, %{"kind" => "usage", "output" => 34}},
                {:event, %{"type" => "result", "outcome" => "completed", "idle" => true}}
              ]} = over(s, answered(id, 4))
    end
  end

  test "a steer read while Claude answers a helper's report opens no turn" do
    {s, id} = telling()
    assert {:ok, s, []} = task(s, helper(id, "h1"))
    assert {:ok, s, [{:after, _, _}]} = Claude.native(s, answered(id, 30))
    assert {:ok, s, []} = task(s, reported(id, "h1"))
    assert {:ok, s, []} = Claude.native(s, follow_up(id))
    assert {:ok, s, [{:write, %{"uuid" => uuid}}]} = Claude.control(s, @steer)
    assert {:ok, s, [{:event, %{"kind" => "reply"}}]} = Claude.native(s, claude_text(id))
    assert {:ok, s, [@accepted]} = Claude.native(s, lifecycle(id, uuid, "started"))
    assert {:ok, %{stage: :idle}, _} = over(s, answered(id, 4))
  end

  test "a steer sent while the turn waits on a helper is read at once" do
    {s, id} = telling()
    assert {:ok, s, []} = task(s, helper(id, "h1"))
    assert {:ok, held, [{:after, _, _}]} = Claude.native(s, answered(id, 30))
    assert {:ok, s, [{:write, %{"uuid" => uuid}}]} = Claude.control(held, @steer)

    assert {:ok, s, []} = Claude.native(s, lifecycle(id, uuid, "started"))

    assert {:ok, s, [{:event, %{"native_turn" => ^uuid}}, @accepted]} =
             Claude.native(s, follow_up(id))

    assert {:ok, %{stage: :held}, [{:after, _, _}]} = Claude.native(s, answered(id, 4))
  end

  # The steer Claude Code is asked to take back, or what else a write asks.
  defp taken_back({:write, %{"request" => %{"subtype" => "cancel_async_message"} = asked}}),
    do: asked["message_uuid"]

  defp taken_back({:write, %{"request" => %{"subtype" => subtype}}}), do: subtype

  @interrupted %{"subtype" => "error_during_execution", "is_error" => true}

  test "a stop first takes back the steers Claude Code still holds, the oldest first" do
    {s, id, first} = steering()

    {s, later} =
      Enum.reduce(2..6, {s, []}, fn n, {s, ids} ->
        steer = %{@steer | "ref" => "s#{n}"}
        assert {:ok, s, [{:write, %{"uuid" => uuid}}]} = Claude.control(s, steer)
        {s, ids ++ [uuid]}
      end)

    assert {:ok, s, asked} = Claude.control(s, %{"type" => "interrupt"})
    assert Enum.map(asked, &taken_back/1) == [first] ++ later ++ ["interrupt"]

    [{:write, %{"request_id" => key}} | _] = asked
    [second, third | rest] = later

    # One the agent got in the same instant is read, and never refused.
    s =
      for {frame, told} <- [
            {lifecycle(id, first, "cancelled"), [@not_steerable]},
            {renamed(key, "success"), []},
            {lifecycle(id, second, "started"), [of(@accepted, "s2")]},
            {lifecycle(id, second, "cancelled"), []},
            {lifecycle(id, third, "started"), [of(@accepted, "s3")]}
          ],
          reduce: s do
        s ->
          assert {:ok, s, ^told} = Claude.native(s, frame)
          s
      end

    s =
      for {uuid, n} <- Enum.with_index(rest, 4), reduce: s do
        s ->
          refused = of(@not_steerable, "s#{n}")
          assert {:ok, s, [^refused]} = Claude.native(s, lifecycle(id, uuid, "cancelled"))
          s
      end

    assert {:ok, %{stage: :done},
            [{:event, %{"kind" => "usage"}}, {:event, %{"outcome" => "interrupted"}}]} =
             Claude.native(s, answered(id, 30, @interrupted))
  end

  # A CLI that does not know the request says so and keeps its steers, and is
  # asked once whatever ends the turn.
  test "a CLI that takes no steer back ends a stopped turn as it is" do
    {s, id, uuid} = steering()
    assert {:ok, s, [asked, _interrupt]} = Claude.control(s, %{"type" => "interrupt"})
    assert taken_back(asked) == uuid
    {:write, %{"request_id" => key}} = asked
    assert {:ok, s, []} = Claude.native(s, renamed(key, "error"))
    assert {:ok, s, [again]} = Claude.control(s, %{"type" => "interrupt"})
    assert taken_back(again) == "interrupt"

    for {ended, outcome} <- [
          {answered(id, 30, @interrupted), "interrupted"},
          {answered(id, 30, %{"queued_turn_count" => 1}), "completed"}
        ] do
      assert {:ok, %{stage: :done},
              [{:event, %{"kind" => "usage"}}, {:event, %{"outcome" => ^outcome}}]} =
               Claude.native(s, ended)
    end
  end

  # Claude Code starts what it still holds right behind the result, so a steer
  # can be read before it is taken back, and the engine takes that word last.
  test "a turn that ends with a steer unread takes it back, and says when the agent had it" do
    waiting = %{"queued_turn_count" => 1}

    past_bound = fn s, id ->
      s =
        Enum.reduce(1..8, s, fn _, s ->
          assert {:ok, s, [{:after, _, _}]} = Claude.native(s, answered(id, 1, waiting))
          assert {:ok, s, []} = Claude.native(s, follow_up(id))
          s
        end)

      Claude.native(s, answered(id, 1, waiting))
    end

    held_too_long = fn s, id ->
      assert {:ok, s, [{:after, _, expiry}]} = Claude.native(s, answered(id, 1, waiting))
      Claude.control(s, expiry)
    end

    failed = &Claude.native(&1, answered(&2, 30, @interrupted))
    limited = &Claude.native(&1, answered(&2, 30, Map.put(@interrupted, "api_error_status", 429)))

    for {ends, last} <- [
          {past_bound, %{"type" => "result", "outcome" => "completed"}},
          {held_too_long, %{"type" => "result", "outcome" => "completed"}},
          {failed, %{"type" => "error", "code" => "native_error"}},
          {limited, %{"type" => "error", "code" => "rate_limited"}}
        ] do
      {s, id, uuid} = steering()
      assert {:ok, %{stage: :done} = s, actions} = ends.(s, id)
      # The result goes out first, whether or not the CLI still reads.
      {events, [asked]} = Enum.split(actions, -1)
      assert taken_back(asked) == uuid
      assert {:event, told} = List.last(events)
      assert Map.take(told, Map.keys(last)) == last
      assert Enum.all?(events, &match?({:event, _}, &1))

      assert {:ok, ^s, []} = Claude.native(s, lifecycle(id, Driver.uuid(), "started"))
      assert {:ok, s, [@accepted]} = Claude.native(s, lifecycle(id, uuid, "started"))
      assert {:ok, ^s, []} = Claude.native(s, lifecycle(id, uuid, "started"))
      assert {:ok, ^s, []} = Claude.native(s, follow_up(id))
    end
  end

  # The result that ends a turn, as Claude Code follows it with no message of
  # another session's waiting: it answers each time it is told to refuse them,
  # and only the second answer ends the turn.
  defp over(s, result) do
    Enum.reduce(1..2, Claude.native(s, result), fn _, told ->
      assert {:ok, %{stage: :closing} = s, [{:write, %{"request_id" => key}} = refusing]} = told
      assert @refusing = refusing
      Claude.native(s, renamed(key, "success"))
    end)
  end

  # Another Claude Code session's message as Claude Code repeats it on its
  # stream once it reads it: the words alone beside the ones it wrote for the
  # agent, which start a turn with more around them than one read midway.
  defp peer(id, uuid, around \\ :midway) do
    wrapped =
      ~s(<cross-session-message from="invented" from-name="Orchard">\nPears?\n</cross-session-message>)

    content =
      if around == :midway,
        do: wrapped,
        else: "Another Claude session sent a message:\n#{wrapped}\n\nThis came from another one."

    %{
      "type" => "user",
      "session_id" => id,
      "uuid" => uuid,
      "parent_tool_use_id" => nil,
      "timestamp" => "2026-02-03T04:05:06.000Z",
      "isReplay" => true,
      "isSynthetic" => true,
      "origin" => %{
        "kind" => "peer",
        "from" => "invented",
        "verifiedPeerPid" => 4242,
        "verifiedLocal" => true,
        "msg_id" => "m1",
        "name" => "Orchard",
        "fromMode" => "prompting",
        "body" => "Pears?"
      },
      "message" => %{"role" => "user", "content" => content}
    }
  end

  # A message Fermix wrote, as Claude Code repeats it once it reads it.
  defp repeated(id, uuid, content),
    do: %{
      "type" => "user",
      "session_id" => id,
      "uuid" => uuid,
      "parent_tool_use_id" => nil,
      "timestamp" => "2026-02-03T04:05:06.000Z",
      "isReplay" => true,
      "message" => %{"role" => "user", "content" => content}
    }

  test "a message of the owner's that Claude Code repeats as it reads it is nobody's news" do
    {opening, id, init} = opened("manual")
    assert {:ok, bound, _} = Claude.native(opening, init)
    assert {:ok, sent, _} = Claude.control(bound, %{"type" => "send", "text" => "Go"})
    {running, other, _uuid} = steering()
    assert {:ok, held, _} = Claude.native(running, answered(other, 30))
    {quiet, last} = running()
    assert {:ok, idle, _} = over(quiet, answered(last, 30))

    picture = %{"type" => "image", "source" => %{"type" => "base64", "data" => "aW52ZW50ZWQ="}}

    for {s, id} <- [
          {opening, id},
          {bound, id},
          {sent, id},
          {running, other},
          {held, other},
          {idle, last}
        ],
        uuid <- [s.turn, List.first(Map.keys(s.steers), Driver.uuid())],
        content <- [
          "Go",
          [%{"type" => "text", "text" => "Go"}],
          [picture, %{"type" => "text", "text" => "Go"}],
          "<command-name>/compact</command-name>",
          "<local-command-stdout>Invented</local-command-stdout>"
        ],
        extra <- [%{}, %{"origin" => %{"kind" => "human"}}, %{"isSynthetic" => true}] do
      assert {:ok, ^s, []} = Claude.native(s, Map.merge(repeated(id, uuid, content), extra))
    end
  end

  test "another session's message shows as its sender's, in the turn that read it" do
    {s, id} = running()
    turn = s.turn
    uuid = Driver.uuid()

    for around <- [:midway, :opening] do
      frame = peer(id, uuid, around)
      assert {:ok, %{turn: ^turn} = next, [{:event, shown}]} = Claude.native(s, frame)

      assert %{"type" => "item", "kind" => "user", "text" => "Pears?", "from" => from} = shown
      assert from == %{title: "Orchard", agent: "claude", kind: "message"}
      assert {:ok, %{stage: :idle}, _} = over(next, answered(id, 30))

      # The item history gives: the message's own row when it opened a turn, or
      # what the agent read while it worked, a row that names the message.
      opened = %{"type" => "user", "uuid" => uuid, "isMeta" => true, "origin" => frame["origin"]}
      read = %{"type" => "queued_command", "source_uuid" => uuid, "origin" => frame["origin"]}
      midway = %{"type" => "attachment", "uuid" => Driver.uuid(), "attachment" => read}

      for row <- [Map.put(opened, "message", frame["message"]), midway] do
        assert [%{item_id: item}] = Claude.items(row, :desktop)
        assert shown["item_id"] == item
      end
    end

    bare = put_in(peer(id, uuid), ["origin"], %{"kind" => "peer", "name" => "Orchard"})
    assert {:ok, ^s, []} = Claude.native(s, bare)
  end

  test "another session's message read with a steer changes neither the turn nor the steer" do
    {s, id, uuid} = steering()
    turn = s.turn
    other = Driver.uuid()
    content = [%{"type" => "text", "text" => "Also check the log"}]
    assert {:ok, s, [@queued]} = Claude.native(s, lifecycle(id, uuid, "queued"))
    assert {:ok, ^s, []} = Claude.native(s, repeated(id, uuid, content))
    assert {:ok, s, [{:event, %{"from" => _}}]} = Claude.native(s, peer(id, other))
    assert {:ok, s, [@accepted]} = Claude.native(s, lifecycle(id, uuid, "started"))

    for {of, state} <- [{other, "started"}, {uuid, "completed"}, {other, "completed"}],
        do: assert({:ok, ^s, []} = Claude.native(s, lifecycle(id, of, state)))

    assert {:ok, %{stage: :idle, turn: ^turn}, _} = over(s, answered(id, 30))
  end

  test "another session's message that reaches a session at rest is refused with its turn" do
    {s, id} = running()
    assert {:ok, idle, _} = over(s, answered(id, 30))
    uuid = Driver.uuid()
    assert {:ok, ^idle, []} = Claude.native(idle, lifecycle(id, uuid, "started"))

    for frame <- [follow_up(id), peer(id, uuid, :opening)],
        do: assert({:error, {:unexpected_turn, _}} = Claude.native(idle, frame))
  end

  test "another session's message that Claude answers in a further turn names that turn" do
    for order <- [:message_first, :init_first] do
      {s, id} = running()
      assert {:ok, s, []} = task(s, helper(id, "h1"))
      assert {:ok, held, [{:after, _, _}]} = Claude.native(s, answered(id, 30))
      uuid = Driver.uuid()
      opened = {:event, %{"type" => "started", "native_turn" => uuid, "model" => "actual"}}

      s =
        case order do
          :message_first ->
            assert {:ok, s, [^opened, {:event, %{"from" => _}}]} =
                     Claude.native(held, peer(id, uuid, :opening))

            assert {:ok, s, []} = Claude.native(s, follow_up(id))
            s

          :init_first ->
            assert {:ok, s, []} = Claude.native(held, follow_up(id))

            assert {:ok, s, [^opened, {:event, %{"from" => _}}]} =
                     Claude.native(s, peer(id, uuid, :opening))

            # A second one is read in the turn the first opened.
            assert {:ok, s, [{:event, %{"from" => _}}]} =
                     Claude.native(s, peer(id, Driver.uuid()))

            s
        end

      assert s.turn == uuid
      assert {:ok, %{stage: :held}, _} = Claude.native(s, answered(id, 4))
    end
  end

  test "another session's message that starts a turn before the owner's shows in this one" do
    {s, id, init} = opened("manual")
    assert {:ok, s, [{:event, %{"from" => _}}]} = Claude.native(s, peer(id, Driver.uuid()))
    assert {:ok, s, [{:event, %{"type" => "bound"}}]} = Claude.native(s, init)
    assert {:ok, s, []} = Claude.control(s, %{"type" => "send", "text" => "Go"})
    assert {:ok, %{stage: :sent}, [{:write, _}]} = Claude.native(s, answered(id, 3))
  end

  test "a turn that leaves nothing running keeps its session for the next send" do
    {s, id} = running()

    assert {:ok, %{stage: :idle} = idle,
            [
              _,
              {:event, %{"type" => "result", "outcome" => "completed", "idle" => true}}
            ]} =
             over(s, answered(id, 30))

    assert {:ok, %{stage: :sent} = next,
            [@accepting, {:write, %{"type" => "user", "uuid" => turn}}]} =
             Claude.control(idle, %{"type" => "send", "text" => "Again"})

    assert turn != s.turn

    assert {:ok, %{usage: nil, held: 0}, [{:event, %{"native_turn" => ^turn}}]} =
             Claude.native(next, follow_up(id))
  end

  test "a turn is over once Claude Code has answered twice that it takes no more messages" do
    for kind <- ["success", "error"] do
      {s, id} = running()
      assert {:ok, %{stage: :closing} = s, [{:write, told}]} = Claude.native(s, answered(id, 30))

      assert %{
               "type" => "control_request",
               "request_id" => first,
               "request" => %{
                 "subtype" => "apply_flag_settings",
                 "settings" => %{"crossSessionInbound" => "refuse"}
               }
             } = told

      # Only the answer to what it was last told counts, once.
      assert {:ok, ^s, []} = Claude.native(s, renamed("another", kind))

      assert {:ok, %{stage: :closing} = s, [{:write, %{"request_id" => second}} = again]} =
               Claude.native(s, renamed(first, kind))

      assert @refusing = again
      assert second != first
      assert {:ok, ^s, []} = Claude.native(s, renamed(first, kind))

      assert {:ok, %{stage: :idle} = idle,
              [
                {:event, %{"kind" => "usage", "output" => 30}},
                {:event, %{"type" => "result", "outcome" => "completed", "idle" => true}}
              ]} = Claude.native(s, renamed(second, kind))

      # A session at rest that says anything is unloaded, so nothing more of
      # either is the engine's to hear.
      for key <- [first, second],
          do: assert({:ok, ^idle, []} = Claude.native(idle, renamed(key, kind)))
    end
  end

  test "a session that rested takes other sessions' messages again for its next turn" do
    {s, id} = running()
    assert {:ok, idle, _} = over(s, answered(id, 30))

    assert {:ok, %{stage: :sent} = next, [{:write, accepting}, {:write, %{"type" => "user"}}]} =
             Claude.control(idle, %{"type" => "send", "text" => "Again"})

    assert %{
             "request_id" => again,
             "request" => %{
               "subtype" => "apply_flag_settings",
               "settings" => %{"crossSessionInbound" => "accept"}
             }
           } = accepting

    # Its answer is nobody's to wait for.
    assert {:ok, ^next, []} = Claude.native(next, renamed(again, "error"))
    assert {:ok, next, [{:event, %{"type" => "started"}}]} = Claude.native(next, follow_up(id))
    assert {:ok, ^next, []} = Claude.native(next, renamed(again, "success"))
  end

  # The turn as its result left it, and the refusal Claude Code has to answer.
  defp closing do
    {s, id} = telling()
    assert {:ok, s, [{:write, %{"request_id" => key}}]} = Claude.native(s, answered(id, 30))
    {s, id, key}
  end

  test "a message that came with a turn's last words is answered in a further turn, still this one" do
    # Claude Code says the turn starts before its init, or says nothing, and
    # answers what it was told before or after.
    for said <- [:started, :nothing], answers <- [0, 1] do
      {s, id, first} = closing()
      uuid = Driver.uuid()

      {s, key} =
        if answers == 1 do
          assert {:ok, s, [{:write, %{"request_id" => key}}]} =
                   Claude.native(s, renamed(first, "success"))

          {s, key}
        else
          {s, first}
        end

      s =
        if said == :started do
          assert {:ok, %{stage: :held} = s, [{:after, _, _}, @accepting]} =
                   Claude.native(s, lifecycle(id, uuid, "started"))

          assert {:ok, ^s, []} = Claude.native(s, renamed(key, "success"))
          assert {:ok, s, []} = Claude.native(s, follow_up(id))
          s
        else
          assert {:ok, s, [{:after, _, _}, @accepting]} = Claude.native(s, follow_up(id))
          s
        end

      # The answer it still owed closes nothing now.
      assert {:ok, %{stage: :running} = s, []} = Claude.native(s, renamed(key, "success"))
      opened = {:event, %{"type" => "started", "native_turn" => uuid, "model" => "actual"}}

      assert {:ok, s, [^opened, {:event, %{"from" => _}}]} =
               Claude.native(s, peer(id, uuid, :opening))

      assert {:ok, s, [{:event, %{"kind" => "reply"}}]} = Claude.native(s, claude_text(id))
      assert {:ok, s, [@refusing]} = Claude.native(s, answered(id, 4))

      # Nor does it close the turn that ran on.
      for old <- [first, key],
          do: assert({:ok, ^s, []} = Claude.native(s, renamed(old, "success")))

      {later, _} = s.closing
      assert {:ok, s, [@refusing]} = Claude.native(s, renamed(later, "success"))
      {last, _} = s.closing

      assert {:ok, %{stage: :idle},
              [
                {:event, %{"kind" => "usage", "input" => 20, "output" => 34}},
                {:event, %{"type" => "result", "outcome" => "completed", "idle" => true}}
              ]} = Claude.native(s, renamed(last, "success"))
    end
  end

  test "a turn that ran on for its bound of messages takes no more, and rests" do
    {s, id, _key} = closing()

    s =
      Enum.reduce(1..8, s, fn n, s ->
        assert {:ok, s, [{:after, _, _} | told]} = Claude.native(s, follow_up(id))
        if n < 8, do: assert([@accepting] = told), else: assert([] == told)
        assert {:ok, s, [@refusing]} = Claude.native(s, answered(id, 1))
        s
      end)

    {first, _} = s.closing
    assert {:ok, %{closing: {second, _}} = s, [_]} = Claude.native(s, renamed(first, "success"))

    assert {:ok, %{stage: :idle}, [{:event, %{"output" => 38}}, {:event, %{"idle" => true}}]} =
             Claude.native(s, renamed(second, "success"))
  end

  test "a steer or an answer that comes as the turn closes is refused, and the close goes on" do
    {s, id, key} = closing()
    assert {:ok, ^s, [@not_steerable]} = Claude.control(s, @steer)
    answer = %{"type" => "answer", "ref" => "gone", "choice" => "allow_once", "answers" => %{}}

    assert {:ok, ^s, [{:event, %{"type" => "rejected", "control" => "answer"}}]} =
             Claude.control(s, answer)

    # A turn that runs on takes one.
    assert {:ok, on, _} = Claude.native(s, lifecycle(id, Driver.uuid(), "started"))
    assert {:ok, _, [{:write, %{"type" => "user"}}]} = Claude.control(on, @steer)

    assert {:ok, %{closing: {second, _}} = s, [@refusing]} =
             Claude.native(s, renamed(key, "success"))

    assert {:ok, %{stage: :idle}, _} = Claude.native(s, renamed(second, "success"))
  end

  test "a stop or its CLI's exit ends a closing turn at once, as its result left it" do
    {s, id, key} = closing()

    for ended <- [Claude.control(s, %{"type" => "interrupt"}), Claude.exited(s)] do
      assert {:ok, %{stage: :done} = done,
              [
                {:event, %{"kind" => "usage", "output" => 30}},
                {:event, %{"type" => "result", "outcome" => "completed"} = result}
              ]} = ended

      refute Map.has_key?(result, "idle")
      assert {:ok, ^done, []} = Claude.native(done, renamed(key, "success"))
      assert {:ok, ^done, []} = Claude.native(done, follow_up(id))
      assert {:ok, ^done, []} = Claude.exited(done)
    end

    # The end of a CLI in any other stage is the engine's to name.
    {running, id} = running()
    assert {:ok, ^running, []} = Claude.exited(running)
    assert {:ok, idle, _} = over(running, answered(id, 30))
    assert {:ok, ^idle, []} = Claude.exited(idle)
  end

  test "a turn whose words come with no word of their start is not the closing one's" do
    {s, id, _key} = closing()

    for {frame, detail} <- [
          {answered(id, 1), "result in stage closing"},
          {claude_text(id), "assistant in stage closing"}
        ],
        do: assert({:error, {:unexpected_turn, ^detail}} = Claude.native(s, frame))
  end

  test "only a session that comes to rest is told to refuse, and only one that rested to accept" do
    # A launch already says that a session takes them as it opens.
    {s, _id, init} = opened("manual")
    assert {:ok, s, _} = Claude.native(s, init)

    assert {:ok, _, [{:write, %{"type" => "user"}}]} =
             Claude.control(s, %{"type" => "send", "text" => "Go"})

    {s, id} = running()
    queued = answered(id, 30, %{"queued_turn_count" => 1})
    assert {:ok, %{stage: :held}, [{:after, _, _}]} = Claude.native(s, queued)
    assert {:ok, stopping, _} = Claude.control(s, %{"type" => "interrupt"})
    assert {:ok, %{stage: :done}, [_, {:event, _}]} = Claude.native(stopping, answered(id, 30))
  end

  # A new session opened with the name `title`, its first message sent.
  defp named(title) do
    {s, id, init} = opened("manual", %{}, %{"title" => title})
    assert {:ok, s, [{:event, %{"type" => "bound"}}]} = Claude.native(s, init)

    assert {:ok, s, [{:write, %{"type" => "user"}}, {:write, rename}]} =
             Claude.control(s, %{"type" => "send", "text" => "Check the totals"})

    assert %{
             "type" => "control_request",
             "request_id" => key,
             "request" => %{"subtype" => "rename_session", "title" => ^title}
           } = rename

    {s, id, key}
  end

  defp renamed(key, "success"),
    do: %{
      "type" => "control_response",
      "response" => %{"subtype" => "success", "request_id" => key}
    }

  defp renamed(key, "error"),
    do: %{
      "type" => "control_response",
      "response" => %{"subtype" => "error", "request_id" => key, "error" => "invented refusal"}
    }

  test "a new session's name follows its first message, and the turn never waits for it" do
    {s, id, key} = named("Check the totals")
    assert {:ok, s, [{:event, %{"type" => "started"}}]} = Claude.native(s, follow_up(id))
    assert {:ok, s, []} = Claude.native(s, renamed(key, "success"))

    assert {:ok, %{stage: :idle} = idle, [_, {:event, %{"idle" => true} = result}]} =
             over(s, answered(id, 30))

    refute Map.has_key?(result, "name")

    # The name goes once: the next message goes alone.
    assert {:ok, _, [@accepting, {:write, %{"type" => "user"}}]} =
             Claude.control(idle, %{"type" => "send", "text" => "Again"})
  end

  test "a name Claude Code refuses is the engine's to hear, and the turn runs on" do
    {s, id, key} = named("Check the totals")
    assert {:ok, s, [{:event, %{"type" => "started"}}]} = Claude.native(s, follow_up(id))

    assert {:ok, s,
            [
              {:event,
               %{"type" => "rejected", "control" => "rename", "reason" => "rename_refused"}}
            ]} =
             Claude.native(s, renamed(key, "error"))

    assert {:ok, %{stage: :idle}, [_, {:event, %{"idle" => true}}]} = over(s, answered(id, 30))
  end

  test "a turn whose name is still unanswered completes, and leaves the session unloaded" do
    {s, id, key} = named("Check the totals")
    assert {:ok, s, [{:event, %{"type" => "started"}}]} = Claude.native(s, follow_up(id))

    assert {:ok, %{stage: :done} = done, [_, {:event, %{"outcome" => "completed"} = result}]} =
             Claude.native(s, answered(id, 30))

    refute Map.has_key?(result, "idle")
    # The result says why, for the engine's log.
    assert result["name"] == "unanswered"
    assert {:ok, ^done, []} = Claude.native(done, renamed(key, "success"))
  end

  # A new session opened to be titled by Claude Code itself, from `words`,
  # its first message sent.
  defp titling(words) do
    {s, id, init} = opened("manual", %{}, %{"title_from" => words})
    assert {:ok, s, [{:event, %{"type" => "bound"}}]} = Claude.native(s, init)

    assert {:ok, s, [{:write, %{"type" => "user"}}, {:write, asked}]} =
             Claude.control(s, %{"type" => "send", "text" => words <> "\n\nAttached files"})

    assert %{"type" => "control_request", "request_id" => key, "request" => request} = asked

    assert request == %{
             "subtype" => "generate_session_title",
             "description" => words,
             "persist" => true
           }

    assert {:ok, s, [{:event, %{"type" => "started"}}]} = Claude.native(s, follow_up(id))
    {s, id, key}
  end

  # Claude Code's answer that it made no title, as 2.1.354 gives it.
  defp untitled(key),
    do: put_in(renamed(key, "success"), ["response", "response"], %{"title" => nil})

  @title_refused {:event,
                  %{"type" => "rejected", "control" => "title", "reason" => "title_refused"}}

  test "a new session asks Claude Code for its title beside its first message, once" do
    {s, id, key} = titling("Check the totals")
    # No title is an answer like any other: nothing for the engine to hear.
    assert {:ok, s, []} = Claude.native(s, untitled(key))

    assert {:ok, idle, [_, {:event, %{"idle" => true}}]} = over(s, answered(id, 30))

    assert {:ok, _, [@accepting, {:write, %{"type" => "user"}}]} =
             Claude.control(idle, %{"type" => "send", "text" => "Again"})
  end

  test "a title Claude Code refuses to make is the engine's to hear, and the turn runs on" do
    {s, id, key} = titling("Check the totals")
    assert {:ok, s, [@title_refused]} = Claude.native(s, renamed(key, "error"))
    assert {:ok, %{stage: :idle}, _} = over(s, answered(id, 30))
  end

  test "a title still being made keeps the session loaded, and its answer is taken at rest" do
    {s, id, key} = titling("Check the totals")

    assert {:ok, %{stage: :idle} = idle, [_, {:event, %{"idle" => true} = result}]} =
             over(s, answered(id, 30))

    refute Map.has_key?(result, "name")
    changed = %{"type" => "system", "subtype" => "session_title_changed", "session_id" => id}
    assert {:ok, ^idle, []} = Claude.native(idle, changed)

    for {answer, heard} <- [{untitled(key), []}, {renamed(key, "error"), [@title_refused]}] do
      assert {:ok, %{stage: :idle} = rested, ^heard} = Claude.native(idle, answer)

      assert {:ok, %{stage: :sent}, [@accepting, {:write, %{"type" => "user"}}]} =
               Claude.control(rested, %{"type" => "send", "text" => "Again"})
    end
  end

  test "a title made during a later turn is taken there, and that turn rests too" do
    {s, id, key} = titling("Check the totals")
    assert {:ok, idle, _} = over(s, answered(id, 30))

    assert {:ok, next, [@accepting, {:write, %{"type" => "user"}}]} =
             Claude.control(idle, %{"type" => "send", "text" => "Again"})

    assert {:ok, next, [{:event, %{"type" => "started"}}]} = Claude.native(next, follow_up(id))
    assert {:ok, %{stage: :idle}, _} = over(next, answered(id, 5))
    assert {:ok, next, [@title_refused]} = Claude.native(next, renamed(key, "error"))
    assert {:ok, %{stage: :idle}, _} = over(next, answered(id, 5))
  end

  test "a title still being made keeps loaded no session that would not rest without it" do
    {s, id, _key} = titling("Check the totals")
    assert {:ok, s, []} = task(s, helper(id, "b1", %{"task_type" => "local_bash"}))
    assert {:ok, %{stage: :done}, [_, {:event, result}]} = Claude.native(s, answered(id, 30))
    refute Map.has_key?(result, "idle")
    # Its title is Claude Code's own to give, so no name went unanswered.
    refute Map.has_key?(result, "name")
  end

  test "a background task, a stop or a queued report leaves the session unloaded" do
    for extra <- [%{"task_type" => "local_bash"}, %{"spawn_depth" => 2}] do
      {s, id} = running()
      assert {:ok, s, []} = task(s, helper(id, "b1", extra))
      assert {:ok, %{stage: :done}, [_, {:event, result}]} = Claude.native(s, answered(id, 30))
      refute Map.has_key?(result, "idle")
    end

    {s, id} = running()
    assert {:ok, stopping, [{:write, _}]} = Claude.control(s, %{"type" => "interrupt"})
    assert {:ok, %{stage: :done}, [_, {:event, _}]} = Claude.native(stopping, answered(id, 30))
  end

  # Claude Code runs a turn where the last command's `cd` left it.
  defp moved(id), do: %{follow_up(id) | "cwd" => "/project/web"}

  test "a session that began in its folder runs on where a command moved to" do
    {s, id} = running()
    assert {:ok, idle, _} = over(s, answered(id, 30))
    assert {:ok, next, _} = Claude.control(idle, %{"type" => "send", "text" => "Again"})
    assert {:ok, next, [{:event, %{"type" => "started"}}]} = Claude.native(next, moved(id))
    assert {:ok, %{stage: :idle}, _} = over(next, answered(id, 5))

    # A helper's report, answered in the same Fermix turn.
    {s, id} = running()
    assert {:ok, s, []} = task(s, helper(id, "h1"))
    assert {:ok, s, [{:after, _, _}]} = Claude.native(s, answered(id, 30))
    assert {:ok, s, []} = task(s, reported(id, "h1"))
    assert {:ok, s, []} = Claude.native(s, moved(id))
    assert {:ok, %{stage: :idle} = idle, _} = over(s, answered(id, 4))

    assert {:error, {:unexpected_turn, "init in stage idle"}} = Claude.native(idle, moved(id))
  end

  test "a moved session is still only itself, and its first turn is in its own folder" do
    {s, id} = running()
    assert {:ok, idle, _} = over(s, answered(id, 30))
    assert {:ok, next, _} = Claude.control(idle, %{"type" => "send", "text" => "Again"})

    assert {:error, {:binding_mismatch, "session id differs"}} =
             Claude.native(next, moved(Driver.uuid()))

    assert {:error, {:binding_mismatch, "init for another folder in stage sent"}} =
             Claude.native(next, Map.delete(moved(id), "cwd"))

    {s, id, init} = opened("manual")
    assert {:ok, s, _} = Claude.native(s, init)
    assert {:ok, sent, _} = Claude.control(s, %{"type" => "send", "text" => "Go"})

    assert {:error, {:binding_mismatch, "init for another folder in stage sent"}} =
             Claude.native(sent, moved(id))
  end

  # Claude Code opens a turn of its own with an init, or with its first words.
  test "a turn of Claude's own that moved leaves the owner's message to run there" do
    for first <- [&follow_up/1, &claude_text/1] do
      {s, id, init} = opened("manual")
      assert {:ok, s, _} = Claude.native(s, init)
      assert {:ok, s, _} = Claude.native(s, first.(id))

      assert {:error, {:unexpected_turn, "a second turn of Claude's own in stage bound"}} =
               Claude.native(s, moved(id))

      assert {:ok, s, []} = Claude.control(s, %{"type" => "send", "text" => "Go"})
      assert {:ok, s, [{:write, %{"type" => "user"}}]} = Claude.native(s, answered(id, 4))
      assert {:ok, _, [{:event, %{"type" => "started"}}]} = Claude.native(s, moved(id))
    end
  end

  test "a retained session that starts a turn of its own is refused" do
    {s, id} = running()
    assert {:ok, idle, [_, {:event, _}]} = over(s, answered(id, 30))

    for {frame, detail} <- [
          {follow_up(id), "init in stage idle"},
          {answered(id, 1), "result in stage idle"},
          {claude_text(id), "assistant in stage idle"}
        ] do
      assert {:error, {:unexpected_turn, ^detail}} = Claude.native(idle, frame)
    end

    assert {:error, :unsupported_decision} =
             Claude.native(idle, %{
               "type" => "control_request",
               "request_id" => "r",
               "request" => %{}
             })
  end

  # A reopened session can start a turn of its own before the owner's
  # message reaches it: Claude Code reporting a helper the stop that ended
  # the last turn took with it.
  defp own_turn(s, id) do
    assert {:ok, s, []} = Claude.native(s, follow_up(id))
    {s, read} = step(s, id, "r1", "Read", %{"file_path" => "/project/notes.md"})
    assert %{"kind" => "tool", "item_id" => "r1", "status" => "running"} = read
    {s, done} = result(s, id, "r1", false)
    assert %{"kind" => "tool_result", "item_id" => "r1", "status" => "completed"} = done

    assert {:ok, s, [{:event, %{"kind" => "reply", "text" => "unasked"}}]} =
             Claude.native(s, claude_text(id))

    s
  end

  test "a turn Claude starts on its own before it answers the opening is the owner's turn's" do
    {s, id, init} = opened("manual")
    s = own_turn(s, id)
    assert {:ok, s, []} = Claude.native(s, answered(id, 3))
    assert {:ok, s, [{:event, %{"type" => "bound", "native_id" => ^id}}]} = Claude.native(s, init)

    assert {:ok, s, [{:write, %{"type" => "user", "uuid" => turn}}]} =
             Claude.control(s, %{"type" => "send", "text" => "Go"})

    assert {:ok, s, [{:event, %{"type" => "started", "native_turn" => ^turn}}]} =
             Claude.native(s, follow_up(id))

    assert {:ok, %{stage: :idle},
            [
              {:event, %{"kind" => "usage", "input" => 20, "output" => 7}},
              {:event, %{"type" => "result", "outcome" => "completed", "idle" => true}}
            ]} = over(s, answered(id, 4))
  end

  test "the owner's message waits for the result of a turn Claude started on its own" do
    for order <- [:init_first, :answered_first] do
      {s, id, init} = opened("manual")

      s =
        case order do
          :init_first ->
            assert {:ok, s, []} = Claude.native(s, follow_up(id))
            assert {:ok, s, [{:event, %{"type" => "bound"}}]} = Claude.native(s, init)
            s

          :answered_first ->
            assert {:ok, s, [{:event, %{"type" => "bound"}}]} = Claude.native(s, init)
            assert {:ok, s, []} = Claude.native(s, follow_up(id))
            s
        end

      assert {:ok, s, []} = Claude.control(s, %{"type" => "send", "text" => "Go"})

      assert {:ok, s, [{:event, %{"kind" => "reply"}}]} = Claude.native(s, claude_text(id))

      assert {:ok, %{stage: :sent} = s,
              [{:write, %{"type" => "user", "message" => %{"content" => [%{"text" => "Go"}]}}}]} =
               Claude.native(s, answered(id, 3))

      assert {:ok, s, [{:event, %{"type" => "started"}}]} = Claude.native(s, follow_up(id))

      assert {:ok, %{stage: :idle}, [{:event, %{"output" => 7}}, {:event, %{"idle" => true}}]} =
               over(s, answered(id, 4))
    end
  end

  test "one turn of Claude's own before the owner's message, and only one" do
    {s, id, init} = opened("manual")
    {:ok, s, _} = Claude.native(s, init)
    {:ok, s, []} = Claude.native(s, follow_up(id))

    assert {:error, {:unexpected_turn, "a second turn of Claude's own in stage bound"}} =
             Claude.native(s, follow_up(id))

    queued = answered(id, 3, %{"queued_turn_count" => 1})

    assert {:error, {:unexpected_turn, "a second turn of Claude's own queued in stage bound"}} =
             Claude.native(s, queued)

    {:ok, s, []} = Claude.native(s, answered(id, 3))

    for {frame, detail} <- [
          {follow_up(id), "a second turn of Claude's own in stage bound"},
          {claude_text(id), "assistant after Claude's own turn in stage bound"},
          {answered(id, 1), "result after Claude's own turn in stage bound"}
        ] do
      assert {:error, {:unexpected_turn, ^detail}} = Claude.native(s, frame)
    end

    {s, id, _} = opened("plan")

    assert {:error, {:incompatible, "permission mode plan asked, manual reported"}} =
             Claude.native(s, follow_up(id))
  end

  test "a turn of Claude's own that opens with its reply rather than its init is still its own" do
    {s, id, init} = opened("manual")
    assert {:ok, s, [{:event, %{"kind" => "reply"}}]} = Claude.native(s, claude_text(id))
    assert {:ok, s, [{:event, %{"type" => "bound"}}]} = Claude.native(s, init)
    assert {:ok, s, []} = Claude.control(s, %{"type" => "send", "text" => "Go"})

    assert {:ok, %{stage: :sent}, [{:write, %{"type" => "user"}}]} =
             Claude.native(s, answered(id, 3))

    {s, id, init} = opened("manual")
    assert {:ok, s, []} = Claude.native(s, answered(id, 3))
    assert {:ok, s, [{:event, %{"type" => "bound"}}]} = Claude.native(s, init)

    assert {:ok, %{stage: :sent}, [{:write, _}]} =
             Claude.control(s, %{"type" => "send", "text" => "Go"})
  end

  test "a turn of Claude's own that fails or is stopped ends the owner's turn" do
    {s, id, init} = opened("manual")
    {:ok, s, _} = Claude.native(s, init)
    {:ok, s, []} = Claude.native(s, follow_up(id))
    {:ok, s, []} = Claude.control(s, %{"type" => "send", "text" => "Go"})
    failed = answered(id, 3, %{"subtype" => "error_during_execution", "is_error" => true})

    assert {:ok, %{stage: :done}, [{:event, %{"type" => "error", "code" => "native_error"}}]} =
             Claude.native(s, failed)

    assert {:ok, stopping, [{:write, %{"request" => %{"subtype" => "interrupt"}}}]} =
             Claude.control(s, %{"type" => "interrupt"})

    for frame <- [failed, answered(id, 3)] do
      assert {:ok, %{stage: :done}, [_, {:event, %{"outcome" => "interrupted"}}]} =
               Claude.native(stopping, frame)
    end
  end

  defp claude_text(id),
    do: %{
      "type" => "assistant",
      "session_id" => id,
      "message" => %{"content" => [%{"type" => "text", "text" => "unasked"}]}
    }

  defp launched(s, id, use_id, answer) do
    block = %{"type" => "tool_result", "tool_use_id" => use_id, "content" => "launched"}

    message = %{
      "type" => "user",
      "session_id" => id,
      "message" => %{"content" => [block]},
      "tool_use_result" => answer
    }

    Claude.native(s, message)
  end

  test "a helper is one subagent item from its call to its report, counting its calls" do
    {s, id} = running()

    input = %{
      "description" => "Find the parser",
      "subagent_type" => "Explore",
      "prompt" => "Look"
    }

    {s, started} = step(s, id, "a1", "Agent", input)

    assert %{"kind" => "subagent", "item_id" => "a1", "status" => "running", "role" => "Explore"} =
             started

    assert %{"category" => "subagent", "summary" => "Find the parser"} = started
    assert is_integer(started["started_at"])
    refute Map.has_key?(started, "name")

    assert {:ok, s, []} =
             launched(s, id, "a1", %{
               "status" => "async_launched",
               "isAsync" => true,
               "agentId" => "a0"
             })

    assert {:ok, s, []} = task(s, helper(id, "h1", %{"tool_use_id" => "a1"}))
    progress = %{"usage" => %{"tool_uses" => 3}}
    frame = Map.merge(helper(id, "h1", %{"tool_use_id" => "a1"}), progress)
    frame = %{frame | "subtype" => "task_progress"}
    assert {:ok, s, [{:event, counted}]} = Claude.native(s, frame)

    assert counted == %{
             "type" => "item",
             "kind" => "subagent",
             "item_id" => "a1",
             "calls" => 3,
             "phase" => "started",
             "status" => "running"
           }

    report =
      Map.merge(reported(id, "h1"), %{"tool_use_id" => "a1", "usage" => %{"tool_uses" => 4}})

    assert {:ok, _, [{:event, ended}]} = task(s, report)

    assert %{"kind" => "subagent", "item_id" => "a1", "status" => "completed", "calls" => 4} =
             ended

    assert %{"phase" => "final"} = ended
    assert is_integer(ended["ended_at"])
  end

  test "a helper the agent waited for ends with its result, and a stopped one reads stopped" do
    {s, id} = running()
    {s, _} = step(s, id, "a1", "Task", %{"description" => "Count", "subagent_type" => "count"})

    answer = %{
      "status" => "completed",
      "totalToolUseCount" => 5,
      "agentId" => "a0",
      "agentType" => "count"
    }

    assert {:ok, s, [{:event, done}]} = launched(s, id, "a1", answer)

    assert %{"kind" => "subagent", "status" => "completed", "calls" => 5, "role" => "count"} =
             done

    {s, _} = step(s, id, "a2", "Agent", %{"description" => "Count"})
    block = %{"type" => "tool_result", "tool_use_id" => "a2", "is_error" => true}
    message = %{"type" => "user", "session_id" => id, "message" => %{"content" => [block]}}

    assert {:ok, s, [{:event, %{"status" => "failed", "item_id" => "a2"} = failed}]} =
             Claude.native(s, message)

    refute Map.has_key?(failed, "role")
    {s, _} = step(s, id, "a3", "Agent", %{"description" => "Wait"})

    assert {:ok, s, []} =
             launched(s, id, "a3", %{"status" => "async_launched", "agentId" => "a3"})

    report = Map.merge(reported(id, "h3"), %{"tool_use_id" => "a3", "status" => "killed"})

    assert {:ok, s, [{:event, %{"status" => "stopped", "item_id" => "a3"}}]} =
             task(s, report)

    other = Map.merge(reported(id, "h4"), %{"tool_use_id" => "nobody"})
    assert {:ok, _, []} = task(s, other)
  end

  test "a helper's own calls and words stay off the main agent's stream" do
    {s, id} = running()
    own = %{"parent_tool_use_id" => "use-h1", "session_id" => id}
    call = %{"type" => "tool_use", "id" => "b9", "name" => "Bash", "input" => %{}}
    said = %{"type" => "text", "text" => "2"}
    result = %{"type" => "tool_result", "tool_use_id" => "b9", "content" => "a.txt"}

    for frame <- [
          Map.merge(own, %{"type" => "assistant", "message" => %{"content" => [call]}}),
          Map.merge(own, %{"type" => "assistant", "message" => %{"content" => [said]}}),
          Map.merge(own, %{"type" => "user", "message" => %{"content" => [result]}})
        ] do
      assert {:ok, next, []} = Claude.native(s, frame)
      assert Map.delete(next, :helper_calls) == Map.delete(s, :helper_calls)
    end
  end

  # What Claude Code says in every turn of what it counted against, each value invented. The
  # driver knows none of these names: the engine reads them.
  defp plan_note(id, more \\ %{}) do
    info = %{
      "status" => "allowed",
      "unifiedWindows" => %{"seven_day" => %{"utilization" => 0.42, "status" => "allowed"}},
      "a part of its own" => [1, nil]
    }

    Map.merge(
      %{"type" => "rate_limit_event", "rate_limit_info" => info, "session_id" => id},
      more
    )
  end

  test "what it says of the owner's plan goes to the engine unread, and changes nothing of the turn" do
    {running, id} = running()
    note = plan_note(id)
    passed = [{:event, %{"type" => "usage_note", "note" => note["rate_limit_info"]}}]

    {closing, _, _} = closing()
    {told, other} = telling()
    assert {:ok, idle, _} = over(told, answered(other, 30))
    assert idle.stage == :idle

    for s <- [running, %{closing | id: id}, %{idle | id: id}],
        do: assert(Claude.native(s, note) == {:ok, s, passed})

    # A turn that is over has nobody to tell.
    done = %{running | stage: :done}
    assert Claude.native(done, note) == {:ok, done, []}
  end

  test "what it says of the plan is dropped where it is too long, or is no note" do
    {s, id} = running()

    for info <- [%{"status" => String.duplicate("a", 8_192)}, "allowed", nil] do
      assert Claude.native(s, plan_note(id, %{"rate_limit_info" => info})) == {:ok, s, []}
    end

    # It is of the session it names, as every frame is.
    assert {:error, {:binding_mismatch, _}} = Claude.native(s, plan_note(Driver.uuid()))
  end

  # What a skill tells the agent comes as a message in the owner's place, which the stream marks
  # `isSynthetic` and the transcript `isMeta`. History never shows it, so the live view does not.
  test "what a skill told the agent is no item of a running turn" do
    {s, id} = running()
    words = [%{"type" => "text", "text" => "Count every crate of the orchard."}]
    frame = %{"type" => "user", "uuid" => Driver.uuid(), "session_id" => id}
    frame = Map.put(frame, "message", %{"role" => "user", "content" => words})
    assert {:ok, ^s, []} = Claude.native(s, Map.put(frame, "isSynthetic", true))
    row = frame |> Map.delete("session_id") |> Map.merge(%{"sessionId" => id, "isMeta" => true})
    assert Claude.items(row, :desktop) == []

    # A frame can have both names of it, and either hides it.
    both = Map.merge(frame, %{"isMeta" => true, "isSynthetic" => false})
    assert {:ok, ^s, []} = Claude.native(s, both)
    assert {:ok, ^s, [_shown]} = Claude.native(s, Map.put(frame, "isSynthetic", false))
  end

  # A command that Claude Code runs itself, as it says so live: a message of no model's, with
  # the line its transcript keeps in a row of the same ID.
  defp printed(id, uuid, command, text, element \\ "local-command-stdout") do
    message = %{
      "id" => Driver.uuid(),
      "role" => "assistant",
      "model" => "<synthetic>",
      "content" => [%{"type" => "text", "text" => text}]
    }

    %{
      "type" => "assistant",
      "uuid" => uuid,
      "session_id" => id,
      "message" => message,
      "local_command_run" => %{"command" => command, "args" => ""},
      "local_command_source" => "<#{element}>#{text}</#{element}>"
    }
  end

  defp kept_row(%{"uuid" => uuid, "session_id" => id, "local_command_source" => said}),
    do: %{
      "type" => "system",
      "subtype" => "local_command",
      "sessionId" => id,
      "uuid" => uuid,
      "content" => said,
      "level" => "info",
      "isMeta" => false
    }

  test "what a command of Claude Code's own prints is a reply, the same live and in history" do
    {s, id} = running()
    grid = "## Context\n\n| Kind | Tokens |\n|---|---|\n| Crates | 12 |"

    for {text, element} <- [
          {"Session color set to: blue", "local-command-stdout"},
          {grid, "local-command-stdout"},
          {"No such color", "local-command-stderr"}
        ] do
      uuid = Driver.uuid()
      frame = printed(id, uuid, "color", text, element)
      assert {:ok, next, [{:event, shown}]} = Claude.native(s, frame)
      assert %{"kind" => "reply", "text" => ^text, "phase" => "final"} = shown

      for audience <- [:phone, :desktop], row = kept_row(frame) do
        assert Claude.items(row, audience) == [
                 %{kind: "reply", text: text, item_id: shown["item_id"]}
               ]
      end

      # It ends the turn well, and says nothing of what it used.
      ended = answered(id, 30, %{"local_command" => "color", "num_turns" => 0})
      assert {:ok, %{stage: :idle}, [{:event, done}]} = over(next, ended)
      assert done == %{"type" => "result", "outcome" => "completed", "idle" => true}
    end
  end

  # A terminal is told its colours in the text itself.
  test "what it prints for a terminal is shown without the codes that paint it" do
    {s, id} = running()
    painted = "\e[1mContext\e[22m \e[38;2;136;136;136m12k\e[39m of 200k"
    frame = printed(id, Driver.uuid(), "context", painted)
    assert {:ok, _, [{:event, %{"text" => "Context 12k of 200k"}}]} = Claude.native(s, frame)
    assert [%{text: "Context 12k of 200k"}] = Claude.items(kept_row(frame), :phone)
  end

  test "what it prints is bounded as a reply is" do
    long = String.duplicate("a", 262_145)
    {_s, id} = running()

    assert [%{text: shown, truncated: true}] =
             id |> printed(Driver.uuid(), "context", long) |> kept_row() |> Claude.items(:phone)

    assert byte_size(shown) == 262_144
  end

  test "a command that printed nothing shows nothing, nor does one that stands for itself" do
    {s, id} = running()
    row = kept_row(printed(id, Driver.uuid(), "color", "Set"))

    for text <- ["", " \n "] do
      frame = printed(id, Driver.uuid(), "color", text)
      assert {:ok, _, []} = Claude.native(s, frame)
      assert Claude.items(kept_row(frame), :desktop) == []
    end

    # Its compaction item stands for this one.
    assert {:ok, _, []} = Claude.native(s, printed(id, Driver.uuid(), "compact", "Compacted"))

    for other <- [
          %{"isMeta" => true},
          %{"isSidechain" => true},
          %{"content" => "<command-name>/color</command-name>"},
          %{"content" => nil}
        ],
        do: assert(Claude.items(Map.merge(row, other), :desktop) == [])

    # What Claude Code says itself after a stop is no command's.
    stopped = printed(id, Driver.uuid(), "color", "No response requested.")
    stopped = Map.drop(stopped, ["local_command_run", "local_command_source"])
    assert {:ok, _, []} = Claude.native(s, stopped)
  end

  # Claude Code says its whole list again while a session runs, at rest too, and after it
  # shortened the session though the list is the same. The names in it are the owner's.
  test "that its commands changed is told without one of them, in a turn and at rest" do
    {running, id} = running()
    {closing, _, _} = closing()
    {told, other} = telling()
    assert {:ok, idle, _} = over(told, answered(other, 30))
    assert idle.stage == :idle

    said = %{
      "type" => "system",
      "subtype" => "commands_changed",
      "commands" => [%{"name" => "orchard", "description" => "Count the crates"}],
      "session_id" => id
    }

    passed = [{:event, %{"type" => "commands_changed"}}]

    for s <- [running, %{closing | id: id}, %{idle | id: id}],
        do: assert(Claude.native(s, said) == {:ok, s, passed})

    done = %{running | stage: :done}
    assert Claude.native(done, said) == {:ok, done, []}
  end
end
