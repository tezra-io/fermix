defmodule FermixCore.Coding.PromptTitleTest do
  use ExUnit.Case, async: true
  alias FermixCoding.SessionMessage
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.Title

  test "a title is the prompt's first line with anything to show, its whitespace collapsed" do
    assert Title.from_prompt("Fix the totals") == "Fix the totals"

    assert Title.from_prompt("\n  \r\n\t  Fix   the\ttotals  \nthen ship it") ==
             "Fix the totals"

    assert Title.from_prompt("Ring\u0007 the  bell\u00A0twice") == "Ring the bell twice"
    assert Title.from_prompt("\u200B\n\u2028Rename the module") == "Rename the module"
  end

  # Codex lists a thread with its first message as the agent read it.
  test "a message another session sent gives its sender's words, never what is around them" do
    sender = %{task_id: "t1", title: "Count the apples", agent: "claude", kind: "message"}
    wrapped = SessionMessage.wrap(sender, "\nPaint  the hull\nand the mast")
    assert Title.from_prompt(wrapped) == "Paint the hull"
    assert Title.from_prompt(SessionMessage.wrap(sender, " ")) == nil
  end

  test "a prompt with nothing to show gives no title" do
    for text <- ["", "   \n\t \r\n ", "\u0007\u0001", "\u200B\u200D", "\u00A0\u3000"] do
      assert Title.from_prompt(text) == nil, inspect(text)
    end
  end

  test "a line of at most 80 characters is the whole title" do
    exact = String.duplicate("a", 75) <> " tail"
    assert String.length(exact) == 80
    assert Title.from_prompt(exact) == exact
  end

  test "a longer line is cut at its last space within the limit and marked as cut" do
    words = String.duplicate("word ", 20)
    title = Title.from_prompt(words)
    assert title == String.trim(String.duplicate("word ", 16)) <> "…"
    assert String.length(title) == 80

    assert Title.from_prompt(String.duplicate("a", 75) <> " tails") ==
             String.duplicate("a", 75) <> "…"
  end

  test "a line with no space within the limit is cut at the limit" do
    title = Title.from_prompt(String.duplicate("x", 200))
    assert title == String.duplicate("x", 79) <> "…"
    assert String.length(title) == 80
  end

  test "characters are counted as they show, and none is split" do
    accented = String.duplicate("e\u0301", 80)
    assert Title.from_prompt(accented) == accented

    family = "\u{1F468}\u200D\u{1F469}\u200D\u{1F467}"
    title = Title.from_prompt(String.duplicate(family, 100))
    assert title == String.duplicate(family, 79) <> "…"
    assert String.length(title) == 80
    assert String.valid?(title)

    assert Title.from_prompt("Übersetze die Überschrift ins Japanische: 見出し") ==
             "Übersetze die Überschrift ins Japanische: 見出し"
  end

  # Invented, and shaped as a real one.
  @secret "ghp_" <> String.duplicate("Zq7", 12)

  test "a title shows no secret its prompt holds" do
    title = Title.from_prompt("export GITHUB_TOKEN=#{@secret} then deploy")
    assert title == "export [REDACTED:env] then deploy"

    title = Title.from_prompt("Try #{@secret}   again")
    refute title =~ "ghp_"
    assert title =~ ~r/\ATry \S*REDACTED\S* again\z/

    # A line that is only a secret leaves only its marker.
    title = Title.from_prompt("\n\t#{@secret}\nthen deploy")
    refute title =~ "ghp_"
    assert title =~ "REDACTED"
  end

  test "a path in a title keeps the owner's own folder" do
    prompt = "Fix /Users/alex/work/build.sh so it runs"
    assert Title.from_prompt(prompt) == prompt
  end

  test "a line is looked at for secrets only as far as a title could show one" do
    # Past the bound the whole key block would be one marker.
    key = "-----BEGIN PRIVATE KEY-----"
    line = "#{key} #{String.duplicate("a", 9_000)} -----END PRIVATE KEY-----"
    assert Title.from_prompt(line) == key <> "…"
  end

  test "a secret the limit would cut is taken out whole before the title is cut" do
    before = String.duplicate("x", 60) <> ":"
    title = Title.from_prompt(before <> @secret <> " then deploy")
    assert String.starts_with?(title, before)
    refute title =~ "ghp_"
    assert String.length(title) <= 80
  end

  @prompt "Check the totals\nand the tax"

  test "a build and a fork carry their name to the CLI, and so does every new Codex thread" do
    new = %{native_id: nil, action: "start", title: "Check the totals", agent: "codex"}
    named = %{title: "Check the totals"}
    assert Live.cli_name(new, @prompt) == named

    for agent <- ~w(codex claude), action <- ~w(build fork) do
      assert Live.cli_name(%{new | action: action, agent: agent}, @prompt) == named
    end
  end

  test "a session Claude Code starts new is titled by Claude Code, from the prompt" do
    new = %{native_id: nil, action: "start", title: "Check the totals", agent: "claude"}
    assert Live.cli_name(new, @prompt) == %{title_from: @prompt}

    # A title needs only how a prompt opens, so a long one is cut.
    assert %{title_from: words} = Live.cli_name(new, String.duplicate("é", 5_000))
    assert words == String.duplicate("é", 1_000)

    # The words are the owner's own, which Claude Code has already.
    prompt = "Try #{@secret} again"
    title = Title.from_prompt(prompt)
    assert Live.cli_name(%{new | title: title}, prompt) == %{title_from: prompt}
    assert Live.cli_name(%{new | title: title, agent: "codex"}, prompt) == %{title: title}
  end

  test "a stand-in, a prompt with nothing to show or a session the CLI holds names none" do
    new = %{native_id: nil, action: "start", title: "Check the totals", agent: "codex"}
    claude = %{new | agent: "claude"}

    for {claim, prompt} <- [
          {%{new | title: "New session"}, "\u200B"},
          {%{new | title: "Codex session", action: "fork"}, @prompt},
          {%{claude | title: "Claude Code session", action: "fork"}, @prompt},
          {%{claude | title: "New session"}, "\u200B"},
          {%{new | native_id: "thread-A", action: "continue"}, @prompt},
          {%{claude | native_id: "session-A", action: "continue"}, @prompt}
        ] do
      assert Live.cli_name(claim, prompt) == %{}, inspect(claim)
    end
  end
end
