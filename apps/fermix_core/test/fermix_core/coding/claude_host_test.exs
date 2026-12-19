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
end
