defmodule FermixCore.Coding.ClaudeHostTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.ClaudeHost

  @host %{binary: "/bin/sh", models: []}
  @selected %{model: "chosen", effort: nil, permissions: %{"mode" => "manual"}}

  defp plan(task) do
    opts = [home: "/nonexistent-home", path: "/bin:/usr/bin", user: "fixture"]
    assert {:ok, %{argv: argv, session_id: id}} = ClaudeHost.plan(task, @host, @selected, opts)
    {Enum.drop_while(argv, &(&1 != "--resume" and &1 != "--session-id")), id}
  end

  test "a fork resumes the source into a session of its own ID, and a resume keeps the source's" do
    {argv, id} = plan(%{native_id: nil, fork_of: "source-id", cwd: "/work"})
    refute id == "source-id"
    assert ["--resume", "source-id", "--fork-session", "--session-id", ^id | _] = argv

    {argv, id} = plan(%{native_id: "source-id", cwd: "/work"})
    assert id == "source-id"
    assert ["--resume", "source-id" | rest] = argv
    refute "--fork-session" in rest or "--session-id" in rest

    {argv, id} = plan(%{native_id: nil, cwd: "/work"})
    assert ["--session-id", ^id | rest] = argv
    refute "--resume" in rest
  end

  test "Claude Code's live list says which sessions a process holds, and which one it works in" do
    entries = [
      %{"sessionId" => "at-prompt", "pid" => 11, "status" => "idle"},
      %{"sessionId" => "answering", "pid" => 12, "status" => "busy"},
      %{"sessionId" => "both", "pid" => 13, "status" => "idle"},
      %{"sessionId" => "both", "pid" => 14, "status" => "busy"},
      %{"sessionId" => "new-word", "pid" => 15, "status" => "thinking"},
      %{
        "sessionId" => "background",
        "kind" => "background",
        "status" => "idle",
        "state" => "running"
      },
      %{"sessionId" => "ended", "kind" => "background", "state" => "completed"},
      %{"sessionId" => "closed", "pid" => 16, "status" => "stopped"}
    ]

    assert ClaudeHost.live(entries) == %{
             "at-prompt" => :quiet,
             "answering" => :working,
             "both" => :working,
             "new-word" => :working,
             "background" => :working
           }
  end
end
