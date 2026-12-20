defmodule FermixCore.ComputerTask.PlannerRequestTest do
  @moduledoc """
  The planner model's request (M119 section 07, "The request as sent"): the
  rules, the window's controls one per line, the instruction, and the schema
  the answer is bound to, in each adapter family's own option.
  """

  use ExUnit.Case, async: true

  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Operation
  alias FermixCore.ComputerTask.PlannerRequest
  alias FermixCore.Providers.Anthropic.Messages
  alias FermixCore.Providers.OpenAI.ChatCompletions
  alias FermixCore.Providers.OpenAI.Responses

  @window "Sketch Board"

  defp choices do
    [
      choice(1, "Layout", :disclosure, [@window, "View"]),
      choice(2, "Grid", :toggle, [@window, "View", "Layout"], 1),
      choice(3, "Margin notes", :toggle, [])
    ]
  end

  defp choice(id, label, operation, path, parent \\ nil) do
    %Choice{
      id: id,
      role: hd(Operation.roles(operation)),
      label: label,
      path: path,
      operation: operation,
      states: Operation.states(operation),
      parent: parent,
      evidence: :present
    }
  end

  describe "the messages" do
    test "the rules, then the controls one per line and the instruction" do
      assert {:ok, [system, user]} = PlannerRequest.build("Turn on Grid.", choices())

      assert system == %{role: "system", content: PlannerRequest.system()}

      assert user == %{
               role: "user",
               content:
                 "Controls:\n" <>
                   "1 | View / Layout | expanded, collapsed\n" <>
                   "2 | Layout / Grid | on, off\n" <>
                   "3 | Margin notes | on, off\n\n" <>
                   "Instruction: Turn on Grid."
             }
    end

    test "the control data is the lines alone" do
      assert PlannerRequest.controls(choices()) ==
               "1 | View / Layout | expanded, collapsed\n2 | Layout / Grid | on, off\n" <>
                 "3 | Margin notes | on, off"
    end
  end

  describe "limits, refused intact before anything is sent" do
    test "an instruction the matcher would not read is not sent either" do
      assert PlannerRequest.build(String.duplicate("a", 513), choices()) ==
               {:stop, :too_long, nil, []}

      assert PlannerRequest.build(<<0xFF, "grid">>, choices()) ==
               {:stop, :unsupported, :invalid_text, []}

      many = for id <- 1..25, do: choice(id, "Option #{id}", :toggle, [])

      assert PlannerRequest.build("Turn on Option 3.", many) ==
               {:stop, :too_many_choices, nil, []}
    end

    test "4 KiB of control data is sent; a byte more is refused" do
      # Each line is "<id> | <label> | on, off" with the label padded to size.
      pad = fn id, size -> String.duplicate("x", size - byte_size("#{id} |  | on, off\n")) end
      sizes = [800, 800, 800, 800, 896]

      sized =
        for {size, id} <- Enum.with_index(sizes, 1), do: choice(id, pad.(id, size), :toggle, [])

      assert byte_size(PlannerRequest.controls(sized)) == 4_095
      assert {:ok, _messages} = PlannerRequest.build("Turn it on.", sized)

      wider = List.update_at(sized, 4, &%{&1 | label: &1.label <> "xx"})
      assert byte_size(PlannerRequest.controls(wider)) == 4_097

      assert PlannerRequest.build("Turn it on.", wider) ==
               {:stop, :too_much_control_data, nil, []}
    end
  end

  describe "the schema" do
    test "a list of goals, each an id, a state and the two quotes, and a stop value" do
      schema = PlannerRequest.schema()

      assert schema.required == ["goals", "stop"]

      assert schema.properties.stop == %{
               type: "string",
               enum: ["none", "ambiguous", "unsupported"]
             }

      goal = schema.properties.goals.items
      assert goal.required == ["id", "state", "control_words", "state_words"]
      assert goal.properties.id == %{type: "integer"}

      assert goal.properties.state == %{
               type: "string",
               enum: ["on", "off", "expanded", "collapsed"]
             }

      assert goal.properties.control_words == %{type: "string"}
      assert goal.properties.state_words == %{type: "string"}
    end

    test "every object is closed and nothing Anthropic's structured outputs refuse is used" do
      schema = PlannerRequest.schema()
      assert schema.additionalProperties == false
      assert schema.properties.goals.items.additionalProperties == false

      text = Jason.encode!(schema)

      for refused <- ~w(maxItems minItems maxLength minLength pattern minimum maximum) do
        refute text =~ refused, refused
      end
    end
  end

  describe "each adapter family's options" do
    test "Anthropic Messages: output_config.format and 768 output tokens" do
      assert PlannerRequest.adapter_opts(Messages) == [
               output_format: %{type: "json_schema", schema: PlannerRequest.schema()},
               max_tokens: 768
             ]
    end

    test "OpenAI Responses: a strict text format and 768 output tokens" do
      assert PlannerRequest.adapter_opts(Responses) == [
               text_format: %{
                 type: "json_schema",
                 name: "window_plan",
                 strict: true,
                 schema: PlannerRequest.schema()
               },
               max_output_tokens: 768
             ]
    end

    test "Chat Completions: a strict response format, 768 output tokens and no sampling setting" do
      assert PlannerRequest.adapter_opts(ChatCompletions) == [
               response_format: %{
                 type: "json_schema",
                 json_schema: %{
                   name: "window_plan",
                   strict: true,
                   schema: PlannerRequest.schema()
                 }
               },
               max_output_tokens: 768,
               temperature: nil
             ]
    end

    test "no family is sent a reasoning setting" do
      for adapter <- [Messages, Responses, ChatCompletions] do
        refute Keyword.has_key?(PlannerRequest.adapter_opts(adapter), :reasoning_effort)
      end
    end
  end
end
