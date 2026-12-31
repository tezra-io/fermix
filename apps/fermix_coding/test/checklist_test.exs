defmodule FermixCoding.ChecklistTest do
  use ExUnit.Case, async: true

  alias FermixCoding.Claude
  alias FermixCoding.Codex

  test "Claude's todos and Codex's turn plan become one checklist with the same states" do
    todos = [
      %{"content" => "Read the parser", "status" => "completed", "activeForm" => "Reading"},
      %{"content" => "Fix rounding", "status" => "in_progress", "activeForm" => "Fixing"},
      %{"content" => "Run the tests", "status" => "pending", "activeForm" => "Running"}
    ]

    plan = [
      %{"step" => "Read the parser", "status" => "completed"},
      %{"step" => "Fix rounding", "status" => "inProgress"},
      %{"step" => "Run the tests", "status" => "pending"}
    ]

    steps = [
      %{"text" => "Read the parser", "state" => "completed"},
      %{"text" => "Fix rounding", "state" => "running"},
      %{"text" => "Run the tests", "state" => "pending"}
    ]

    expected = {:ok, %{"item_id" => "checklist", "steps" => steps, "count" => 3}}
    assert Claude.Items.checklist(%{"todos" => todos}) == expected
    assert Codex.Items.checklist(plan) == expected
  end

  test "a cleared list is an empty checklist, and anything else is none" do
    assert {:ok, %{"steps" => [], "count" => 0}} = Claude.Items.checklist(%{"todos" => []})
    assert Claude.Items.checklist(%{"todos" => "soon"}) == :none
    assert Claude.Items.checklist(nil) == :none
    assert Codex.Items.checklist(%{"step" => "x"}) == :none
  end

  test "a long list keeps its first forty steps and counts them all, each step cut short" do
    todos =
      for i <- 1..55,
          do: %{"content" => "Step #{i} " <> String.duplicate("é", 200), "status" => "pending"}

    assert {:ok, %{"steps" => steps, "count" => 55}} = Claude.Items.checklist(%{"todos" => todos})
    assert length(steps) == 40
    assert Enum.all?(steps, &(byte_size(&1["text"]) <= 160 and String.valid?(&1["text"])))
  end

  test "a step with no words or a state the agent never named is left out" do
    todos = [
      %{"content" => "  ", "status" => "pending"},
      %{"content" => "Ship it", "status" => "deferred"},
      %{"status" => "pending"},
      %{"content" => "Review", "status" => "pending"}
    ]

    assert {:ok, %{"steps" => [%{"text" => "Review", "state" => "pending"}], "count" => 1}} =
             Claude.Items.checklist(%{"todos" => todos})
  end
end
