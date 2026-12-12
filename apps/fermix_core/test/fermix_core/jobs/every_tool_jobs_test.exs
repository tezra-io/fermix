defmodule FermixCore.Jobs.EveryToolJobsTest do
  @moduledoc """
  The home's setting for a job that names no tools (`[fermix_core.jobs]
  every_tool_jobs`): read through the context's `:jobs_config` when a caller
  hands one in, else from the application's jobs settings. The second test sets
  those and restores them, so the module is not async.
  """
  use ExUnit.Case, async: false

  alias FermixCore.Jobs.EveryToolJobs

  describe "mode/1" do
    test "asks unless the jobs config says to refuse" do
      assert EveryToolJobs.mode(%{jobs_config: []}) == :ask
      assert EveryToolJobs.mode(%{jobs_config: [every_tool_jobs: "ask"]}) == :ask
      assert EveryToolJobs.mode(%{jobs_config: [every_tool_jobs: "refuse"]}) == :refuse
    end

    test "reads the application's jobs settings when the context hands none in" do
      previous = Application.get_env(:fermix_core, :jobs, [])
      on_exit(fn -> Application.put_env(:fermix_core, :jobs, previous) end)

      Application.put_env(:fermix_core, :jobs, Keyword.delete(previous, :every_tool_jobs))
      assert EveryToolJobs.mode(%{}) == :ask

      Application.put_env(:fermix_core, :jobs, Keyword.put(previous, :every_tool_jobs, "refuse"))
      assert EveryToolJobs.mode(%{}) == :refuse
    end

    # No value lets such a job go ahead unasked, so one that reads like it
    # might (`false`, "allow") is refused loud, never taken as either.
    test "any other value fails loud" do
      for value <- [false, true, "allow", "no", nil] do
        assert_raise ArgumentError, fn ->
          EveryToolJobs.mode(%{jobs_config: [every_tool_jobs: value]})
        end
      end
    end
  end
end
