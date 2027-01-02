defmodule FermixCoding.CodexTerminalTest do
  use ExUnit.Case, async: true

  alias FermixCoding.Codex.Approvals
  alias FermixCoding.Codex.Messages
  alias FermixCoding.Codex.Terminal

  @command "item/commandExecution/requestApproval"
  @file_change "item/fileChange/requestApproval"
  @permissions "item/permissions/requestApproval"
  @ask "item/tool/requestUserInput"
  @elicitation "mcpServer/elicitation/request"

  @place %{cwd: "/orchard/shelf", home: "/orchard", changes: nil, helper: nil}
  @rule %{"acceptWithExecpolicyAmendment" => %{"execpolicy_amendment" => ["touch", "row"]}}
  @touch %{
    "kind" => "command",
    "itemId" => "c1",
    "reason" => "May I make the file?",
    "command" => "/bin/zsh -lc 'touch row'",
    "cwd" => "/orchard/shelf",
    "availableDecisions" => ["accept", @rule, "cancel"]
  }
  @note [
    %{
      "path" => "/orchard/shelf/note.txt",
      "kind" => %{"type" => "add"},
      "diff" => "a first line\n"
    }
  ]

  describe "the card of a request" do
    test "is a turn's own, less every stop, with a plain no" do
      reach = %{"permissions" => %{"network" => %{"enabled" => true}}, "cwd" => "/orchard/shelf"}
      question = %{"id" => "q1", "question" => "Which wood?", "options" => [%{"label" => "Oak"}]}
      link = %{"serverName" => "pantry", "message" => "Sign in", "mode" => "url"}
      link = Map.put(link, "url", "https://pantry.example/in")
      form = %{"serverName" => "pantry", "message" => "Which shelf?", "mode" => "form"}

      form =
        Map.put(form, "requestedSchema", %{"properties" => %{"row" => %{"type" => "string"}}})

      tool = %{
        "serverName" => "pantry",
        "message" => "Allow it?",
        "requestedSchema" => %{"properties" => %{}},
        "_meta" => %{
          "codex_approval_kind" => "mcp_tool_call",
          "tool_name" => "count",
          "persist" => ["session", "always"]
        }
      }

      for {method, params, changes, kind, kinds} <- [
            {@command, @touch, nil, "command", ~w(allow_once save_rule deny)},
            {@command, %{@touch | "availableDecisions" => ["accept", "decline", "cancel"]}, nil,
             "command", ~w(allow_once deny)},
            {@command, Map.delete(@touch, "availableDecisions"), nil, "command",
             ~w(allow_once deny)},
            {@file_change, %{"itemId" => "c1"}, @note, "edit", ~w(allow_once deny)},
            {@file_change, %{"itemId" => "c1", "grantRoot" => "/orchard"}, @note, "edit",
             ~w(allow_session allow_once deny)},
            # Nobody allows a change that Codex lists no files of.
            {@file_change, %{"itemId" => "c1"}, nil, "edit", ~w(deny)},
            {@permissions, reach, nil, "permission", ~w(allow_once allow_session deny)},
            {@ask, %{"questions" => [question]}, nil, "question", ~w(submit)},
            {@elicitation, tool, nil, "tool", ~w(allow_once allow_session deny)},
            {@elicitation, link, nil, "elicitation", ~w(allow_once deny)},
            {@elicitation, form, nil, "question", ~w(submit deny)}
          ] do
        place = %{@place | changes: changes}
        assert {:ok, card, replies} = Terminal.card(method, params, place)
        own = Map.put(place, :patches, %{"c1" => changes})
        assert {:ok, ^kind, info, fields} = Approvals.describe(method, params, own)
        assert {card["kind"], card["title"], card["detail"]} == {kind, info.title, info.detail}
        assert {card["fields"], card["item_id"]} == {fields, nil}
        assert Enum.map(card["choices"], & &1["kind"]) == kinds
        assert Enum.sort(Map.keys(replies)) == Enum.sort(for c <- card["choices"], do: c["id"])
      end
    end

    test "shows the change that the request is about" do
      assert {:ok, card, _} =
               Terminal.card(@file_change, %{"itemId" => "c1"}, %{@place | changes: @note})

      assert card["title"] == "Create note.txt"
      assert card["detail"] =~ "a first line"
    end

    test "says which helper asks" do
      detail = fn helper ->
        assert {:ok, card, _} = Terminal.card(@command, @touch, %{@place | helper: helper})
        card["detail"]
      end

      own = detail.(nil)
      assert detail.("Quince") == "Asked by the helper Quince.\n\n" <> own
      assert detail.(:unnamed) == "Asked by a helper of this session.\n\n" <> own
      # Nothing that could pass for another line of the card is shown as a name.
      assert detail.("Quince\nReason: none") == detail.(:unnamed)
    end

    test "is none when it cannot be shown whole, shows nothing or is of no kind known here" do
      long = %{@touch | "command" => String.duplicate("a", 42_000)}
      assert Terminal.card(@command, long, @place) == {:error, :too_long_to_show}
      blank = %{"command" => " \n"}
      assert Terminal.card(@command, blank, @place) == {:error, :nothing_to_show}
      # Nor is it once a helper's name stands there.
      place = %{@place | helper: "Quince"}
      assert Terminal.card(@command, blank, place) == {:error, :nothing_to_show}

      for {method, params} <- [{"item/tool/call", %{}}, {@command, %{}}, {@ask, %{}}],
          do: assert(Terminal.card(method, params, @place) == {:error, :unsupported_decision})
    end
  end

  describe "the result of a choice" do
    test "is what Codex offered, and its plain no" do
      assert {:ok, card, replies} = Terminal.card(@command, @touch, @place)

      assert for(c <- card["choices"], do: Terminal.result(replies[c["id"]], %{})) == [
               {:ok, %{"decision" => "accept"}},
               {:ok, %{"decision" => @rule}},
               {:ok, %{"decision" => "decline"}}
             ]
    end

    test "has the answers to a question that holds the turn" do
      asked = %{"questions" => [%{"id" => "q1", "question" => "Which wood?", "options" => nil}]}
      assert {:ok, card, replies} = Terminal.card(@ask, asked, @place)
      [%{"id" => submit}] = card["choices"]

      assert Terminal.result(replies[submit], %{"q1" => "Oak"}) ==
               {:ok, %{"answers" => %{"q1" => %{"answers" => ["Oak"]}}}}
    end

    test "refuses what is asked where it saves a rule against it" do
      host = fn action ->
        rule = %{"host" => "pantry.example", "action" => action}
        %{"applyNetworkPolicyAmendment" => %{"network_policy_amendment" => rule}}
      end

      offered = ["accept", host.("allow"), host.("deny")]
      params = %{@touch | "availableDecisions" => offered}
      assert {:ok, card, replies} = Terminal.card(@command, params, @place)

      assert for(c <- card["choices"], do: {c["kind"], Terminal.bars?(replies[c["id"]])}) == [
               {"allow_once", false},
               {"save_rule", false},
               {"save_rule", true},
               {"deny", false}
             ]
    end

    test "is none for an answer that no choice gives" do
      for {value, answers} <- [
            {nil, %{}},
            {:answers, %{}},
            {:message, %{}},
            {%{"decision" => "accept"}, %{"q1" => "Oak"}},
            {%{"action" => "accept"}, %{"q1" => "Oak"}}
          ],
          do: assert(Terminal.result(value, answers) == :invalid)
    end
  end

  describe "a question that does not hold the turn" do
    @wood %{"title" => "Should the shelf be pine or oak?", "options" => ["Pine", "Oak"]}
    @where %{"title" => "Which wall?", "options" => nil}

    test "is a message that carries one" do
      item = %{
        "type" => "agentMessage",
        "id" => "c1",
        "text" => "Should the shelf be pine or oak?"
      }

      asking = Map.merge(item, %{"delivery" => "async", "questions" => [@wood]})
      assert Terminal.question(asking) == {:ok, [@wood]}

      for none <- [
            item,
            %{asking | "questions" => nil},
            %{asking | "questions" => []},
            %{asking | "delivery" => nil},
            %{asking | "type" => "userMessage"}
          ],
          do: assert(Terminal.question(none) == :error)
    end

    test "has a card that is answered, in one of its options or in the owner's words" do
      assert {:ok, card, _replies} = Terminal.question_card([@wood, @where])
      assert {card["kind"], card["title"]} == {"question", "Codex has a question"}
      assert card["detail"] == "Answer the questions below."
      assert [%{"kind" => "submit", "label" => "Answer"}] = card["choices"]
      pine = %{"label" => "Pine", "value" => "Pine"}
      oak = %{"label" => "Oak", "value" => "Oak"}

      assert card["fields"] == [
               %{
                 "id" => "1",
                 "label" => @wood["title"],
                 "options" => [pine, oak],
                 "free_text" => true
               },
               %{"id" => "2", "label" => "Which wall?", "options" => [], "free_text" => true}
             ]
    end

    test "has no card where a part of it cannot be shown" do
      for odd <- [
            [],
            [%{"title" => " "}],
            [%{"options" => ["Oak"]}],
            [@wood, %{"title" => "Which wall?", "options" => [""]}],
            [%{"title" => "Which wall?", "options" => "the long one"}],
            List.duplicate(@where, 13)
          ],
          do: assert(Terminal.question_card(odd) == {:error, :invalid_question})

      long = %{"title" => String.duplicate("a", 42_000), "options" => nil}
      assert Terminal.question_card([long]) == {:error, :too_long_to_show}
    end

    # As Codex's own terminal writes it, to the letter.
    test "is answered by a message in Codex's form, which names each part" do
      assert Terminal.message("call_1", [@wood], %{"1" => "Oak"}) ==
               {:ok,
                "<send_user_message_question_reply>\n" <>
                  ~S([{"answer":"Oak","question":"Should the shelf be pine or oak?",) <>
                  ~S("questionItemId":"[\"request_user_input_async\",\"call_1\",0]"}]) <>
                  "\n</send_user_message_question_reply>"}

      answers = %{"1" => "Oak", "2" => "The one by the door"}
      assert {:ok, text} = Terminal.message("call_1", [@wood, @where], answers)
      said = %{"type" => "userMessage", "content" => [%{"type" => "text", "text" => text}]}
      assert Terminal.answered(said) == {:ok, [{"call_1", 0}, {"call_1", 1}]}

      # The history shows it as the answer.
      assert {:ok, [_, %{question: "Which wall?", answers: ["The one by the door"]}]} =
               Messages.answers(said["content"])

      assert Terminal.message("call_1", [@wood, @where], %{"1" => "Oak"}) == :invalid
    end

    test "is answered by name in no other message" do
      form = &"<send_user_message_question_reply>\n#{&1}\n</send_user_message_question_reply>"
      part = &Jason.encode!([%{"question" => "Which wall?", "answer" => "Left"} |> Map.merge(&1)])
      named = &part.(%{"questionItemId" => &1})

      for text <- [
            "Oak",
            form.("no list"),
            form.("[]"),
            form.(part.(%{})),
            form.(named.("call_1")),
            form.(named.(~s(["another_tool","call_1",0]))),
            form.(named.(~s(["request_user_input_async","call_1",-1]))),
            form.(named.(~s(["request_user_input_async",7,0])))
          ] do
        said = %{"type" => "userMessage", "content" => [%{"type" => "text", "text" => text}]}
        assert {text, Terminal.answered(said)} == {text, :error}
      end

      assert Terminal.answered(%{"type" => "userMessage"}) == :error
    end
  end
end
