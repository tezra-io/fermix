defmodule FermixCore.Coding.PromptTitleTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.Execution
  alias FermixCore.Coding.Executor.Live

  test "a title is the prompt's first line with anything to show, its whitespace collapsed" do
    assert Execution.prompt_title("Fix the totals") == "Fix the totals"

    assert Execution.prompt_title("\n  \r\n\t  Fix   the\ttotals  \nthen ship it") ==
             "Fix the totals"

    assert Execution.prompt_title("Ring\u0007 the  bell\u00A0twice") == "Ring the bell twice"
    assert Execution.prompt_title("\u200B\n\u2028Rename the module") == "Rename the module"
  end

  test "a prompt with nothing to show keeps the new session's title" do
    for text <- ["", "   \n\t \r\n ", "\u0007\u0001", "\u200B\u200D", "\u00A0\u3000"] do
      assert Execution.prompt_title(text) == "New session", inspect(text)
    end
  end

  test "a line of at most 80 characters is the whole title" do
    exact = String.duplicate("a", 75) <> " tail"
    assert String.length(exact) == 80
    assert Execution.prompt_title(exact) == exact
  end

  test "a longer line is cut at its last space within the limit and marked as cut" do
    words = String.duplicate("word ", 20)
    title = Execution.prompt_title(words)
    assert title == String.trim(String.duplicate("word ", 16)) <> "…"
    assert String.length(title) == 80

    assert Execution.prompt_title(String.duplicate("a", 75) <> " tails") ==
             String.duplicate("a", 75) <> "…"
  end

  test "a line with no space within the limit is cut at the limit" do
    title = Execution.prompt_title(String.duplicate("x", 200))
    assert title == String.duplicate("x", 79) <> "…"
    assert String.length(title) == 80
  end

  test "characters are counted as they show, and none is split" do
    accented = String.duplicate("e\u0301", 80)
    assert Execution.prompt_title(accented) == accented

    family = "\u{1F468}\u200D\u{1F469}\u200D\u{1F467}"
    title = Execution.prompt_title(String.duplicate(family, 100))
    assert title == String.duplicate(family, 79) <> "…"
    assert String.length(title) == 80
    assert String.valid?(title)

    assert Execution.prompt_title("Übersetze die Überschrift ins Japanische: 見出し") ==
             "Übersetze die Überschrift ins Japanische: 見出し"
  end

  test "a session the CLI opens new takes its title as the CLI's name, never a stand-in" do
    new = %{native_id: nil, action: "start", title: "Check the totals", agent: "codex"}
    assert Live.cli_title(new) == "Check the totals"
    assert Live.cli_title(%{new | action: "build"}) == "Check the totals"
    assert Live.cli_title(%{new | action: "fork", agent: "claude"}) == "Check the totals"

    for stand_in <- [
          %{new | title: "New session"},
          %{new | title: "Codex session"},
          %{new | title: "Claude Code session", agent: "claude"},
          %{new | native_id: "thread-A", action: "continue"},
          %{new | action: "review_once"}
        ] do
      assert Live.cli_title(stand_in) == nil, inspect(stand_in)
    end
  end
end
