defmodule FermixCore.Coding.SessionNoteTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.Provider
  alias FermixCore.Coding.Executor.SessionNote
  alias FermixCore.Coding.Executor.SessionTools

  @home [home: "/nonexistent-home", path: "/bin:/usr/bin", user: "fixture"]

  defp plan(installed, more \\ []) do
    find = fn name -> if name in installed, do: "/tools/" <> name end
    opts = more ++ @home
    task = %{agent: "codex", native_id: nil, cwd: "/work"}
    host = %{binary: "/bin/sh"}
    selected = %{model: "chosen", effort: nil, permissions: %{}}
    assert {:ok, plan} = Provider.plan(task, host, selected, [find_executable: find] ++ opts)
    plan
  end

  test "a Codex session is told of Claude Code exactly when it is installed" do
    assert %{note: note} = plan(["codex", "claude"])
    assert note == SessionNote.codex(find_executable: fn "claude" -> "/tools/claude" end)
    assert note =~ "`claude -p"
    assert %{note: nil} = plan(["codex"])
  end

  defp claude(opts) do
    task = %{agent: "claude", native_id: nil, cwd: "/work"}
    host = %{binary: "/bin/sh", models: []}
    selected = %{model: nil, effort: nil, permissions: %{}}
    assert {:ok, plan} = ClaudeHost.plan(task, host, selected, opts ++ @home)
    at = Enum.find_index(plan.argv, &(&1 == "--append-system-prompt"))
    Enum.at(plan.argv, at + 1)
  end

  # Told only where the tools are there to use: a note about tools a session
  # does not have sends its agent looking for them.
  test "a session is told of the other sessions and the list exactly when it has the tools" do
    assert claude([]) == SessionNote.claude([])
    assert claude(session_tools: false) == SessionNote.claude([])
    refute claude([]) =~ "message_session"
    refute claude([]) =~ "project_backlog"
    refute plan(["codex", "claude"]).note =~ "message_session"

    for note <- [
          claude(session_tools: true),
          plan(["codex", "claude"], session_tools: true).note,
          plan(["codex"], session_tools: true).note
        ] do
      assert note =~ "`list_sessions`"
      assert note =~ "`message_session`"
      assert note =~ "end your turn"
      # The name both CLIs give the tool, with which Claude Code finds it.
      assert note =~ "`mcp__#{SessionTools.server()}__project_backlog`"
    end
  end

  test "what each agent is told of sessions and the list comes after what it is told without them" do
    alone = SessionNote.claude([])
    assert [^alone, sessions, list] = paragraphs(SessionNote.claude(session_tools: true))
    # Only Claude Code has messages of its own, which these tools do not replace.
    assert sessions =~ "SendMessage"

    find = [find_executable: fn "claude" -> "/tools/claude" end]
    installed = SessionNote.codex(find)
    told = [session_tools: true] ++ find
    assert [^installed, sessions, ^list] = paragraphs(SessionNote.codex(told))
    refute sessions =~ "SendMessage"

    absent = [session_tools: true, find_executable: fn _ -> nil end]
    assert paragraphs(SessionNote.codex(absent)) == [sessions, list]
  end

  defp paragraphs(note), do: String.split(note, "\n\n")

  # Each thing told is one paragraph: a stray line break would read as a second one.
  test "each paragraph is a single line" do
    opts = [session_tools: true, find_executable: fn _ -> "/tools/claude" end]

    for note <- [SessionNote.codex(opts), SessionNote.claude(opts)],
        paragraph <- paragraphs(note),
        do: refute(paragraph =~ "\n" or paragraph =~ "  ")
  end
end
