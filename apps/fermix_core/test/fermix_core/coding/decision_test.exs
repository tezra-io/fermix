defmodule FermixCore.Coding.DecisionTest do
  use ExUnit.Case, async: true
  alias FermixCoding.Driver
  alias FermixCoding.McpRequest
  alias FermixCoding.Wire
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Decision

  @r %{thread_id: "native", task_id: "task", turn_id: "turn"}
  @question %{
    "type" => "decision",
    "kind" => "question",
    "title" => "Browser",
    "detail" => "Which browser?",
    "ref" => "hidden-id",
    "fields" => [
      %{
        "id" => "provider-question",
        "label" => "Browser",
        "options" => [%{"label" => "Firefox", "value" => "private-value"}]
      }
    ],
    "choices" => [%{"id" => "provider-submit", "kind" => "submit", "label" => "Answer"}]
  }
  test "only opaque advertised choices map to the live provider question" do
    {:ok, c} = Decision.issue(@question, @r, "worker")
    refute inspect(c.view) =~ "provider-"
    refute inspect(c.view) =~ "private-value"
    choice = hd(c.view.choices).id
    req = %{"choice_id" => choice, "digest" => c.digest}
    assert {:error, :answer_required} = Decision.answer(c, req)
    field = hd(c.view.fields)
    answer = %{"field_id" => field.field_id, "value" => hd(field.options).id}

    assert {:ok, %{ref: "hidden-id", choice: "provider-submit", answers: answers}} =
             Decision.answer(c, Map.put(req, "answers", [answer]))

    assert answers == %{"provider-question" => "private-value"}

    assert {:error, :invalid_answer} =
             Decision.answer(c, Map.put(req, "answers", [%{answer | "value" => "custom"}]))

    {:ok, other} = Decision.issue(@question, @r, "different")
    assert {:error, :changed_action} = Decision.answer(other, req)

    assert {:error, _} =
             Decision.issue(
               %{@question | "fields" => [%{"id" => "broken", "label" => "Unanswerable"}]},
               @r,
               "w"
             )
  end

  describe "a character that the owner could not see" do
    @rlo <<0x202E::utf8>>
    @blank <<0x200B::utf8>>
    @joiner <<0x200D::utf8>>

    test "stands in what would run as its escape, and its line breaks as they are" do
      said = "rm a#{@rlo}b\n\techo c#{@joiner}d\r\nls#{@blank}\re"
      rule = %{"match" => "rm #{@rlo}", "destination" => "here", "impact" => "i", "revoke" => "r"}

      choices = [
        %{"id" => "one", "kind" => "allow_once", "label" => "Allow once"},
        %{"id" => "all", "kind" => "save_rule", "label" => "Allow rm #{@rlo}", "rule" => rule}
      ]

      for kind <- ~w(command permission tool network) do
        asked = %{@question | "kind" => kind, "title" => "Run a#{@blank}b", "detail" => said}
        {:ok, card} = Decision.issue(%{asked | "fields" => [], "choices" => choices}, @r, "w")
        assert card.view.title == "Run a\\u{200B}b"
        assert card.view.detail == "rm a\\u{202E}b\n\techo c\\u{200D}d\r\nls\\u{200B}\\re"
        assert card.step == %{title: card.view.title, detail: card.view.detail}
        assert %{title: title, detail: detail} = Decision.request(card)
        assert {title, detail} == {card.view.title, card.view.detail}

        assert [_once, %{id: all, label: "Allow rm \\u{202E}"}] = card.view.choices
        req = %{"choice_id" => all, "digest" => card.digest}
        assert {:ok, %{rule: shown}} = Decision.preview(card, req, "phone")
        assert shown == %{rule | "match" => "rm \\u{202E}"}
        # What is kept and run is what was asked.
        assert card.choices[all]["rule"] == rule
      end
    end

    test "stands so in words too, but for what joins their letters" do
      said = "a#{@rlo}b c#{@joiner}d"
      shown = "a\\u{202E}b c#{@joiner}d"
      [field] = @question["fields"]
      field = %{field | "label" => said, "options" => [%{"label" => said, "value" => said}]}

      for kind <- ~w(question plan elicitation edit) do
        asked = %{@question | "kind" => kind, "title" => said, "detail" => said}
        {:ok, card} = Decision.issue(%{asked | "fields" => [field]}, @r, "w")
        assert %{title: ^shown, detail: ^shown, fields: [asks]} = card.view
        assert %{label: ^shown, options: [%{id: option, label: ^shown}]} = asks

        answer = %{"field_id" => asks.field_id, "value" => option}
        req = %{"choice_id" => hd(card.view.choices).id, "digest" => card.digest}
        # The answer goes back in the harness's own words.
        assert {:ok, %{answers: answers}} =
                 Decision.answer(card, Map.put(req, "answers", [answer]))

        assert answers == %{"provider-question" => said}
      end
    end
  end

  test "whatever a tool server asks, its card is one the engine shows" do
    asks = fn field -> %{"properties" => %{"size" => field}, "required" => ["size"]} end
    choice = &%{"type" => "string", "enum" => &1}
    plain = %{"type" => "string"}

    for {schema, kind} <- [
          {asks.(plain), "question"},
          {asks.(%{plain | "type" => "boolean"}), "question"},
          {asks.(%{"type" => "array", "items" => choice.(["a", "b"])}), "question"},
          {asks.(choice.(["", "low"])), "elicitation"},
          {asks.(choice.(Enum.map(1..25, &"#{&1}"))), "elicitation"},
          {asks.(Map.put(choice.(["a"]), "enumNames", [""])), "elicitation"},
          {%{"properties" => Map.new(1..13, &{"f#{&1}", plain})}, "elicitation"},
          {%{"properties" => %{}}, "elicitation"},
          {nil, "elicitation"}
        ] do
      request = %{"serverName" => "s", "message" => "Which?", "requestedSchema" => schema}
      assert {^kind, info, fields} = McpRequest.card(request)
      {card, _handle} = Driver.question(kind, Map.put(info, :item_id, nil), %{}, fields)
      assert {:ok, %{view: %{kind: ^kind}}} = Decision.issue(card, @r, "worker")
    end
  end

  test "a number too long for one is no number, and the card stays open" do
    assert Wire.number("number", " 1.5 ") == {:ok, 1.5}

    for takes <- ~w(number whole_number), long = String.duplicate("9", 400) do
      assert Wire.number(takes, long) == :error
      assert Wire.number(takes, long <> ".5") == :error
    end
  end

  test "a multi-select native question accepts unique offered choices only", _ do
    field =
      hd(@question["fields"])
      |> Map.merge(%{
        "multiple" => true,
        "options" => [
          %{"label" => "First", "value" => "a"},
          %{"label" => "Second", "value" => "b"}
        ]
      })

    {:ok, card} = Decision.issue(%{@question | "fields" => [field]}, @r, "w1")
    [f] = card.view.fields
    assert f.multiple
    values = Enum.map(f.options, & &1.id)

    reply = fn items ->
      Decision.answer(card, %{
        "digest" => card.digest,
        "choice_id" => hd(card.view.choices).id,
        "answers" => [%{"field_id" => f.field_id, "value" => items}]
      })
    end

    assert {:ok, %{answers: %{"provider-question" => ["a", "b"]}}} = reply.(values)
    assert {:error, :invalid_answer} = reply.([hd(values), hd(values)])
    assert {:error, :invalid_answer} = reply.(["not-offered"])
  end

  describe "a form with a field that may stay empty" do
    setup do
      fields = [
        %{"id" => "bed", "label" => "Bed", "free_text" => true},
        %{"id" => "note", "label" => "Note", "free_text" => true, "required" => false},
        %{
          "id" => "herbs",
          "label" => "Herbs",
          "multiple" => true,
          "options" => [%{"label" => "Mint", "value" => "m"}],
          "required" => false
        }
      ]

      %{fields: fields}
    end

    test "says so of that field alone", ctx do
      {:ok, card} = Decision.issue(%{@question | "fields" => ctx.fields}, @r, "w")

      assert Enum.map(card.view.fields, &{&1.label, Map.fetch(&1, :required)}) == [
               {"Bed", :error},
               {"Note", {:ok, false}},
               {"Herbs", {:ok, false}}
             ]

      # As the harnesses that say nothing of it have always been shown.
      told = [%{hd(ctx.fields) | "free_text" => true} |> Map.put("required", true)]
      {:ok, card} = Decision.issue(%{@question | "fields" => told}, @r, "w")
      refute Map.has_key?(hd(card.view.fields), :required)
    end

    test "is sent without it, and never without another", ctx do
      {:ok, card} = Decision.issue(%{@question | "fields" => ctx.fields}, @r, "w")
      [bed, note, herbs] = Enum.map(card.view.fields, & &1.field_id)
      [%{id: mint}] = List.last(card.view.fields).options

      for {given, read} <- [
            {%{bed => "north"}, %{"bed" => "north"}},
            {%{bed => "north", herbs => [mint]}, %{"bed" => "north", "herbs" => ["m"]}},
            {%{bed => "north", note => "dry", herbs => [mint]},
             %{"bed" => "north", "note" => "dry", "herbs" => ["m"]}}
          ],
          do: assert({:ok, %{answers: ^read}} = answered(card, given))

      for given <- [%{}, %{note => "dry"}, %{bed => "north", "none" => "x"}],
          do: assert(answered(card, given) == {:error, :answer_required})

      for given <- [%{bed => "north", herbs => ["rue"]}, %{"none" => "x"}],
          do: assert(answered(card, given) == {:error, :invalid_answer})
    end
  end

  # Once a card is answered it is gone, so what its harness could not take is refused first.
  test "a field that takes a number is answered with one", _ do
    fields = [
      %{"id" => "rows", "label" => "Rows", "free_text" => true, "takes" => "whole_number"},
      %{
        "id" => "ph",
        "label" => "Acidity",
        "free_text" => true,
        "takes" => "number",
        "required" => false
      }
    ]

    {:ok, card} = Decision.issue(%{@question | "fields" => fields}, @r, "w")
    [rows, ph] = Enum.map(card.view.fields, & &1.field_id)

    for {given, read} <- [
          {%{rows => " 4 ", ph => "6.5"}, %{"rows" => " 4 ", "ph" => "6.5"}},
          {%{rows => "4", ph => "6"}, %{"rows" => "4", "ph" => "6"}},
          {%{rows => "-4"}, %{"rows" => "-4"}}
        ],
        do: assert({:ok, %{answers: ^read}} = answered(card, given))

    for given <- [
          %{rows => "four"},
          %{rows => "4.5"},
          %{rows => ""},
          %{rows => "4", ph => "sour"},
          %{rows => "4", ph => "6.5 or so"}
        ],
        do: assert(answered(card, given) == {:error, :invalid_answer})

    unknown = [%{hd(fields) | "takes" => "colour"}]

    assert Decision.issue(%{@question | "fields" => unknown}, @r, "w") ==
             {:error, :unsupported_decision}
  end

  defp answered(card, given) do
    Decision.answer(card, %{
      "digest" => card.digest,
      "choice_id" => hd(card.view.choices).id,
      "answers" => for({id, value} <- given, do: %{"field_id" => id, "value" => value})
    })
  end

  test "an action too large to display can only be declined with a choice the agent offered" do
    allow = %{"id" => "vendor-yes", "kind" => "allow_once", "label" => "Allow once"}
    deny = %{"id" => "vendor-no", "kind" => "deny", "label" => "Decline"}

    action = %{
      @question
      | "kind" => "edit",
        "fields" => [],
        "choices" => [allow, deny],
        "detail" => String.duplicate("line\n", 6400) <> "last change"
    }

    assert {:ok, card} = Decision.issue(action, @r, "worker")
    assert %{blocked_reason: "action_too_large", choices: [%{kind: "deny", id: id}]} = card.view
    refute card.view.detail =~ "last change"

    assert {:ok, %{choice: "vendor-no"}} =
             Decision.answer(card, %{"choice_id" => id, "digest" => card.digest})

    assert {:error, :unsupported_decision} =
             Decision.issue(%{action | "choices" => [allow]}, @r, "worker")
  end

  test "a plan to review is a card of its own kind, its detail the plan as written" do
    plan = %{
      @question
      | "kind" => "plan",
        "title" => "Review the plan",
        "detail" => "## Plan\n\n1. Retry three times.\n",
        "fields" => [],
        "choices" => [%{"id" => "vendor-yes", "kind" => "allow_once", "label" => "Approve plan"}]
    }

    assert {:ok, %{view: %{kind: "plan", detail: "## Plan\n\n1. Retry three times.\n"}}} =
             Decision.issue(plan, @r, "worker")
  end

  test "an answer says why only where its choice takes the owner's words on it" do
    yes = %{"id" => "vendor-yes", "kind" => "allow_once", "label" => "Approve plan"}
    no = %{"id" => "vendor-no", "kind" => "deny", "label" => "Keep planning", "reason" => true}
    plan = Map.merge(@question, %{"kind" => "plan", "fields" => [], "choices" => [yes, no]})
    assert {:ok, card} = Decision.issue(plan, @r, "worker")
    assert [approve, %{reason: true} = keep] = card.view.choices
    refute is_map_key(approve, :reason)

    answer = fn choice, more ->
      Decision.answer(card, Map.merge(%{"digest" => card.digest, "choice_id" => choice.id}, more))
    end

    assert {:ok, %{choice: "vendor-no", reason: "Use oak"}} =
             answer.(keep, %{"reason" => "Use oak"})

    for choice <- [approve, keep] do
      assert {:ok, plain} = answer.(choice, %{})
      refute is_map_key(plain, :reason)
    end

    assert answer.(approve, %{"reason" => "Use oak"}) == {:error, :invalid_choice}

    for odd <- [false, 1, "yes"] do
      assert {:error, :unsupported_decision} =
               Decision.issue(%{plan | "choices" => [%{no | "reason" => odd}]}, @r, "worker")
    end
  end

  test "a card names the step it gates by the item ID the agent gave, or null" do
    assert {:ok, %{view: %{item_id: nil}}} = Decision.issue(@question, @r, "worker")

    named = Map.put(@question, "item_id", "toolu_01Orchard")
    assert {:ok, %{view: %{item_id: "toolu_01Orchard"}}} = Decision.issue(named, @r, "worker")

    deny = %{"id" => "vendor-no", "kind" => "deny", "label" => "Decline"}
    blocked = %{named | "detail" => String.duplicate("x", 40_000), "choices" => [deny]}

    assert {:ok, %{view: %{blocked_reason: "action_too_large", item_id: "toolu_01Orchard"}}} =
             Decision.issue(blocked, @r, "worker")

    for bad <- ["", String.duplicate("u", 129), 7] do
      assert {:error, :unsupported_decision} =
               Decision.issue(Map.put(@question, "item_id", bad), @r, "worker")
    end
  end

  test "a save choice without a complete description is never accepted" do
    unsafe = %{"id" => "save", "kind" => "save_rule", "label" => "Save"}

    assert {:error, :unsupported_decision} =
             Decision.issue(%{@question | "choices" => [unsafe]}, @r, "worker")
  end

  test "several complete actions and a large stream fit a frame without truncated approval controls" do
    cards =
      for _n <- 1..4, into: %{} do
        {:ok, c} =
          Decision.issue(%{@question | "detail" => String.duplicate("x", 30_000)}, @r, "w")

        {c.id, c}
      end

    state = %{r: @r, cards: cards, items: [], seq: 0}

    updated =
      Enum.reduce(1..180, state, fn _, s ->
        Activity.append(s, %{"kind" => "reply", "text" => String.duplicate("a", 1200)})
      end)

    page = Activity.snapshot(updated, :phone, 0)
    assert page.resync
    assert byte_size(Jason.encode!(page)) < 60_000
    assert length(page.pending) == 4

    for header <- page.pending do
      assert header.must_open
      refute Map.has_key?(header, :choices)
      refute Map.has_key?(header, :digest)
    end
  end
end
