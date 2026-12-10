defmodule FermixCore.Jobs.EveryToolJobs do
  @moduledoc """
  The home's setting for a job that names no tools, set up, changed, resumed
  or run now on the owner's own turn after outside content
  (`Capabilities.AccessGate.job_tools_verdict/3`): `[fermix_core.jobs]
  every_tool_jobs` in `config.toml`.

    * `"ask"`, and absent: the owner is asked first, each time.
    * `"refuse"`: nobody is asked, and the call is refused as it is on a turn
      that cannot ask, a new job told to name its tools, except a new job
      bound to a skill whose own tool list passes, which `schedule_job` gives
      that list instead under either value. It is for a home where nobody
      can answer (an eval home), which would otherwise wait out the
      question's window on every such call.

  Neither value lets such a job go ahead unasked.
  """

  @doc """
  Whether the owner is asked about such a job, or the call refused. Read from
  the context's `:jobs_config` when a caller hands one in (a test), else from
  the application's jobs settings. Any other value raises.
  """
  @spec mode(map()) :: :ask | :refuse
  def mode(context) when is_map(context) do
    config =
      Map.get_lazy(context, :jobs_config, fn -> Application.get_env(:fermix_core, :jobs, []) end)

    case Keyword.get(config, :every_tool_jobs, "ask") do
      "ask" ->
        :ask

      "refuse" ->
        :refuse

      other ->
        raise ArgumentError, ~s(every_tool_jobs is "ask" or "refuse", got: #{inspect(other)})
    end
  end
end
