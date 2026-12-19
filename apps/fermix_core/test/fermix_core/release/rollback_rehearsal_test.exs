defmodule FermixCore.Release.RollbackRehearsalTest do
  @moduledoc """
  The rollback rehearsal's driver and its three fixtures run in every suite
  against this tree's test build (`verify_coding_rollback.py --source`), in
  every role, the target's refusal of each store by an unknown floor and the
  settings step included.
  A fixture that names a module, a function or a shape this tree no longer has
  fails here, before a tag, instead of in the release job after one
  (docs/RELEASING.md, Rollback).

  It proves the fixtures and the driver run against this tree. It does not
  prove that two releases can trade a home: only the release job, with the
  target's published engine, does that.
  """
  use ExUnit.Case, async: true

  # Eight stages, each one boot of the test build; the slowest runner boots about
  # seven times slower than the others.
  @moduletag timeout: 400_000

  test "the rollback rehearsal runs on this tree in every role, each store's refusal included" do
    {output, status} =
      System.cmd("uv", ["run", "scripts/release/verify_coding_rollback.py", "--source"],
        cd: umbrella_root(),
        stderr_to_stdout: true
      )

    assert status == 0, output

    assert output =~
             "Verified the source tree in every role: memory.db opened, coding.db opened, " <>
               "history.db opened; refused by unknown floor 9001: coding.db, history.db, memory.db"

    # A key and a guarded value the target's registry lacks, and one key a
    # declaration records, each back after the target's save.
    assert output =~
             ~r/kept across the rollback: key \S+ \[\S+\] \S+ = .+, value \S+ \[\S+\] \S+ = .+, record \S+ \[\S+\] \S+ = .+ \(\[\S+\] \S+ \S+\)/,
           output
  end

  # `mix test` runs with cwd set to the app directory; the driver runs from the
  # umbrella's root.
  defp umbrella_root do
    Mix.Project.build_path() |> Path.dirname() |> Path.dirname()
  end
end
