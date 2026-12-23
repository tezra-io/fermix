defmodule FermixCore.Coding.SessionNoteTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Provider
  alias FermixCore.Coding.Executor.SessionNote

  defp plan(installed) do
    find = fn name -> if name in installed, do: "/tools/" <> name end
    opts = [home: "/nonexistent-home", path: "/bin:/usr/bin", user: "fixture"]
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

  # A note is one paragraph: a stray line break would read as a second one.
  test "each note is a single line" do
    notes = [
      SessionNote.codex(find_executable: fn _ -> "/tools/claude" end),
      SessionNote.claude()
    ]

    for note <- notes, do: refute(note =~ "\n" or note =~ "  ")
  end
end
