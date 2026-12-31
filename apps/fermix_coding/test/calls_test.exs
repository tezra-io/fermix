defmodule FermixCoding.CallsTest do
  use ExUnit.Case, async: true

  alias FermixCoding.Claude
  alias FermixCoding.Codex

  @dir "/work/tip-calculator"

  test "a Claude call is counted by what it did, in the agent's words where it gave some" do
    bash = %{"command" => "python3 -m unittest -q\necho done", "description" => "Run the tests"}

    assert Claude.Calls.said("Bash", bash, @dir) == %{
             "category" => "run",
             "summary" => "Run the tests"
           }

    assert Claude.Calls.said("Bash", Map.delete(bash, "description"), @dir) ==
             %{"category" => "run", "summary" => "python3 -m unittest -q"}

    read = %{"file_path" => @dir <> "/src/tip.py"}

    assert Claude.Calls.said("Read", read, @dir) == %{
             "category" => "read",
             "summary" => "src/tip.py"
           }

    edit = %{"file_path" => @dir <> "/tests/test_tip.py", "old_string" => "a"}

    assert %{"category" => "edit", "summary" => "tests/test_tip.py"} =
             Claude.Calls.said("Edit", edit, @dir)

    assert %{"category" => "search", "summary" => "def split"} =
             Claude.Calls.said("Grep", %{"pattern" => "def split"}, @dir)

    assert %{"category" => "search", "summary" => "**/*.py"} =
             Claude.Calls.said("Glob", %{"pattern" => "**/*.py"}, @dir)

    assert Claude.Calls.said(
             "WebFetch",
             %{"url" => "https://docs.python.org/3/library/decimal.html"},
             @dir
           ) ==
             %{"category" => "web", "summary" => "docs.python.org"}

    assert %{"category" => "web", "summary" => "round half up"} =
             Claude.Calls.said("WebSearch", %{"query" => "round half up"}, @dir)

    assert Claude.Calls.said("mcp__github__search_issues", %{"q" => "x"}, @dir) ==
             %{"category" => "mcp", "server" => "github", "summary" => "search_issues"}

    task = %{
      "description" => "Review the diff",
      "subagent_type" => "reviewer",
      "prompt" => "long"
    }

    assert Claude.Calls.said("Task", task, @dir) == %{
             "category" => "subagent",
             "summary" => "Review the diff"
           }

    assert Claude.Calls.said("TodoWrite", %{"todos" => []}, @dir) == %{"category" => "plan"}

    assert Claude.Calls.said("ExitPlanMode", %{"plan" => "secret"}, @dir) ==
             %{"category" => "plan", "summary" => "Proposed a plan"}

    assert Claude.Calls.said(
             "AskUserQuestion",
             %{"questions" => [%{"question" => "secret"}]},
             @dir
           ) ==
             %{"category" => "other", "summary" => "Asked a question"}

    skill = %{"skill" => "update-config", "args" => "secret"}

    assert Claude.Calls.said("Skill", skill, @dir) ==
             %{"category" => "other", "summary" => "Used the update-config skill"}

    assert Claude.Calls.said("Skill", %{"skill" => String.duplicate("s", 121)}, @dir) ==
             %{"category" => "other"}

    assert Claude.Calls.said("Bash", "not a map", @dir) == %{"category" => "run"}
  end

  test "no path above the session folder is ever named" do
    for path <- [
          "/Users/someone/.ssh/config",
          @dir <> "/../other/config",
          "../../config",
          @dir <> "-b/config",
          "~/.ssh/config",
          "~someone/.ssh/config"
        ] do
      assert Claude.Calls.said("Read", %{"file_path" => path}, @dir)["summary"] == "config"
    end

    assert Claude.Calls.said("LS", %{"path" => @dir <> "/lib"}, @dir)["summary"] == "lib"
    assert Claude.Calls.said("Read", %{"file_path" => "lib/a.ex"}, @dir)["summary"] == "lib/a.ex"

    assert Claude.Calls.said("Read", %{"file_path" => @dir <> "/lib/a.ex"}, nil)["summary"] ==
             "a.ex"
  end

  test "a long or multi-line subject is one line cut to a whole character" do
    long = String.duplicate("é", 200)
    summary = Claude.Calls.said("Bash", %{"description" => long}, @dir)["summary"]
    assert byte_size(summary) <= 160 and String.valid?(summary)

    assert Claude.Calls.said("Bash", %{"description" => "  ", "command" => "ls\n"}, @dir)[
             "summary"
           ] ==
             "ls"

    assert Claude.Calls.said("Grep", %{"pattern" => "\n"}, @dir) == %{"category" => "search"}
  end

  test "a Codex command that only reads or searches counts as such, any other as a run" do
    read = [
      %{
        "type" => "read",
        "command" => "cat src/tip.py",
        "name" => "tip.py",
        "path" => @dir <> "/src/tip.py"
      }
    ]

    item = %{"type" => "commandExecution", "command" => "/bin/zsh -lc 'cat src/tip.py'"}

    assert Codex.Calls.said(Map.put(item, "commandActions", read), @dir) ==
             %{"category" => "read", "summary" => "src/tip.py", "count" => 1}

    # Each file is counted once, and one Codex could not name is not counted.
    unnamed = [%{"type" => "read", "command" => "cat -", "path" => nil}]
    two = [%{hd(read) | "path" => @dir <> "/src/tax.py"} | read ++ read ++ unnamed]

    assert %{"category" => "read", "count" => 2} =
             Codex.Calls.said(Map.put(item, "commandActions", two), @dir)

    assert Codex.Calls.said(Map.put(item, "commandActions", unnamed), @dir) == %{
             "category" => "read"
           }

    search = [%{"type" => "search", "command" => "rg split", "query" => "split", "path" => nil}]

    assert Codex.Calls.said(Map.put(item, "commandActions", search), @dir) ==
             %{"category" => "search", "summary" => "split"}

    mixed = read ++ [%{"type" => "unknown", "command" => "make"}]

    assert Codex.Calls.said(Map.put(item, "commandActions", mixed), @dir) ==
             %{"category" => "run", "summary" => "cat src/tip.py"}

    change = %{
      "type" => "fileChange",
      "changes" => [
        %{"path" => @dir <> "/src/tip.py", "kind" => %{"type" => "update"}, "diff" => ""}
      ]
    }

    assert Codex.Calls.said(change, @dir) == %{"category" => "edit", "summary" => "src/tip.py"}

    mcp = %{
      "type" => "mcpToolCall",
      "server" => "github",
      "tool" => "list_pulls",
      "arguments" => %{}
    }

    assert Codex.Calls.said(mcp, @dir) == %{
             "category" => "mcp",
             "server" => "github",
             "summary" => "list_pulls"
           }

    assert Codex.Calls.said(Map.delete(mcp, "server"), @dir) == %{
             "category" => "mcp",
             "summary" => "list_pulls"
           }

    assert Codex.Calls.said(%{"type" => "webSearch", "query" => "decimal"}, @dir) == %{
             "category" => "web",
             "summary" => "decimal"
           }

    helper = %{"type" => "collabAgentToolCall", "tool" => "spawnAgent"}

    assert Codex.Calls.said(Map.put(helper, "prompt", "Check\nmore"), @dir) == %{
             "category" => "subagent",
             "summary" => "Check"
           }

    # A step on a helper with nothing said to it is named by what it does,
    # and one Codex adds later by its category alone.
    for {tool, words} <- [
          {"wait", "Waited for helpers"},
          {"closeAgent", "Closed a helper"},
          {"sendInput", "Messaged a helper"}
        ] do
      for prompt <- [nil, ""] do
        call = Map.merge(helper, %{"tool" => tool, "prompt" => prompt})
        assert Codex.Calls.said(call, @dir) == %{"category" => "subagent", "summary" => words}
      end
    end

    assert Codex.Calls.said(%{helper | "tool" => "promoteAgent"}, @dir) == %{
             "category" => "subagent"
           }

    assert Codex.Calls.said(%{"type" => "imageGeneration"}, @dir) == %{"category" => "other"}
  end
end
