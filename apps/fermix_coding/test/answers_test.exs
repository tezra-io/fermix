defmodule FermixCoding.AnswersTest do
  use ExUnit.Case, async: true

  alias FermixCoding.Answers
  alias FermixCoding.Claude
  alias FermixCoding.Codex

  @wood "Should the shelf be pine or oak?"
  @boards "How many boards?"

  # The end of the step by which Claude Code asked, as its transcript and its stream keep it.
  defp ended(told, more \\ %{}) do
    result = Map.merge(%{"type" => "tool_result", "tool_use_id" => "ask-1"}, more)

    %{
      "type" => "user",
      "uuid" => "row-1",
      "toolUseResult" => told,
      "message" => %{"role" => "user", "content" => [result]}
    }
  end

  defp asked(questions, answers, notes \\ %{}) do
    questions = for q <- questions, do: %{"question" => q, "header" => "Shelf", "options" => []}
    notes = Map.new(notes, fn {question, note} -> {question, %{"notes" => note}} end)
    %{"questions" => questions, "answers" => answers, "annotations" => notes}
  end

  # The owner's answer given in Codex's own terminal.
  defp told(entries, around \\ & &1) do
    json =
      entries
      |> Enum.with_index(fn {question, answer}, n ->
        item = Jason.encode!(["request_user_input_async", "call-1", n])
        %{"question" => question, "answer" => answer, "questionItemId" => item}
      end)
      |> Jason.encode!()

    message(
      around.("<send_user_message_question_reply>\n#{json}\n</send_user_message_question_reply>")
    )
  end

  defp message(text) do
    content = [%{"type" => "text", "text" => text, "text_elements" => []}]
    %{"type" => "userMessage", "id" => "m1", "content" => content}
  end

  test "the step by which Claude Code asked ends with what was answered, in the order asked" do
    told =
      asked([@wood, @boards, "Painted?"], %{@boards => "Three", @wood => "Pine, Oak"}, %{
        @wood => "as thin as it goes"
      })

    for client <- [:desktop, :phone] do
      assert Claude.items(ended(told), client) == [
               %{
                 kind: "tool_result",
                 item_id: "ask-1",
                 status: "completed",
                 question_count: 3,
                 questions: [
                   %{text: @wood, answers: ["Pine, Oak"], note: "as thin as it goes"},
                   %{text: @boards, answers: ["Three"]},
                   %{text: "Painted?"}
                 ]
               }
             ]
    end

    # An older record lists the answers to one question.
    several = asked([@wood], %{@wood => ["Pine", "Oak"]})

    assert [%{questions: [%{answers: ["Pine", "Oak"]}]}] =
             Claude.items(ended(several), :desktop)
  end

  test "a step that was declined, or that asked nothing, says nothing of an answer" do
    refused = ended("Error: The owner declined.", %{"is_error" => true})
    told = asked([@wood], %{@wood => "Pine"})

    for row <- [
          refused,
          ended(told, %{"is_error" => true}),
          ended(%{"questions" => [], "answers" => %{}}),
          ended(%{"questions" => [%{"header" => "Shelf"}], "answers" => %{}}),
          ended(asked([""], %{"" => "Pine"})),
          ended(%{"questions" => "one", "answers" => "two"}),
          ended(%{"answers" => %{@wood => "Pine"}})
        ] do
      assert [%{kind: "tool_result"} = item] = Claude.items(row, :desktop)
      refute is_map_key(item, :questions) or is_map_key(item, :question_count)
    end
  end

  test "an answer given in Codex's terminal is the owner's message, without Codex's form" do
    both = told([{@wood, "Pine"}, {@boards, "Four, please"}])

    for client <- [:desktop, :phone] do
      assert Codex.items(both, client) == [
               %{
                 kind: "user",
                 item_id: "m1",
                 text: "Pine\nFour, please",
                 question_count: 2,
                 questions: [
                   %{text: @wood, answers: ["Pine"]},
                   %{text: @boards, answers: ["Four, please"]}
                 ]
               }
             ]
    end

    assert [%{text: "", questions: [%{text: @wood} = open]}] =
             Codex.items(told([{@wood, " "}]), :phone)

    refute is_map_key(open, :answers)
  end

  test "anything but that whole form stays the owner's words" do
    for odd <- [
          told([{@wood, "Pine"}], &("Look: " <> &1)),
          told([{@wood, "Pine"}], &(&1 <> "\nAnd the lid?")),
          told([]),
          told([{"", "Pine"}]),
          message("<send_user_message_question_reply>\n[1]\n</send_user_message_question_reply>"),
          message("<send_user_message_question_reply>\nno\n</send_user_message_question_reply>")
        ] do
      %{"content" => [%{"text" => text}]} = odd
      assert Codex.items(odd, :desktop) == [%{kind: "user", item_id: "m1", text: text}]
    end
  end

  test "questions, answers and notes are bounded, and a question says that it was cut" do
    long = String.duplicate("é", 3_000)
    asked = for n <- 1..15, do: %{question: "#{n} #{long}", answers: [long, long], note: long}
    assert %{questions: shown, question_count: 15} = Answers.of(asked)
    assert length(shown) == 12

    for question <- shown do
      assert question.cut
      assert byte_size(question.text) in 2_040..2_048
      assert byte_size(question.note) in 2_040..2_048
      assert question.answers |> Enum.join() |> byte_size() |> Kernel.in(4_090..4_096)
      assert Enum.all?([question.text, question.note | question.answers], &String.valid?/1)
    end

    many = [%{question: @wood, answers: List.duplicate("x", 40), note: nil}]
    assert %{questions: [%{answers: kept, cut: true}]} = Answers.of(many)
    assert length(kept) == 24

    # An answer that no longer fits beside the others is left out, not cut to a few letters.
    few = [%{question: @wood, answers: [String.duplicate("x", 4_094), "Oak", "Pine"], note: nil}]
    assert %{questions: [%{answers: [_long], cut: true}]} = Answers.of(few)

    # The longest of them still fits an item (700,000 bytes), whatever it is made of.
    worst = String.duplicate(<<1>>, 9_000)
    most = for _ <- 1..20, do: %{question: worst, answers: [worst], note: worst}
    assert byte_size(Jason.encode!(Answers.of(most))) < 600_000
  end

  test "an answer to Codex is a whole message, though its questions are bounded" do
    thirteen = for n <- 1..13, do: {"#{n} " <> String.duplicate("q", 3_000), "Plank #{n}"}
    assert [item] = Codex.items(told(thirteen), :desktop)
    assert item.text == Enum.map_join(1..13, "\n", &"Plank #{&1}")
    assert {item.question_count, length(item.questions)} == {13, 12}
    assert Enum.all?(item.questions, & &1.cut)
    refute is_map_key(item, :truncated)

    long = String.duplicate("é", 150_000)
    assert [%{truncated: true, text: text}] = Codex.items(told([{@wood, long}]), :phone)
    assert byte_size(text) == 262_144
  end

  test "a row that ends two steps does not say which one asked" do
    row =
      update_in(ended(asked([@wood], %{@wood => "Pine"})), ["message", "content"], fn [one] ->
        [one, %{one | "tool_use_id" => "other-2"}]
      end)

    assert [_ask, _other] = items = Claude.items(row, :desktop)
    refute Enum.any?(items, &is_map_key(&1, :questions))
  end
end
