defmodule FermixTestSupport.ManagementJob do
  @moduledoc """
  Waits for a management job (`FermixCore.Management.Jobs`) to end, by the event
  its end emits. A poll with a bound of its own fails on a busy runner although
  the job is only slow.
  """

  import ExUnit.Assertions, only: [assert_receive: 2, refute: 1]

  alias FermixCore.Management.Jobs
  alias FermixTestSupport.TelemetryCapture

  @ends_ms 10_000

  @doc """
  The view of a job that has ended, however it ended. `jobs` is what
  `Jobs.get/2` takes. Call it from the test process.
  """
  @spec ended!(String.t(), keyword()) :: Jobs.view()
  def ended!(job_id, jobs) when is_binary(job_id) and is_list(jobs) do
    # Attached before the read, so an end between the two is not missed.
    TelemetryCapture.attach([[:fermix, :management_job, :complete]], session_id: job_id)
    view(Jobs.get(job_id, jobs), job_id, jobs)
  end

  defp view({:ok, %{"status" => "running"}}, job_id, jobs) do
    assert_receive {:telemetry, [:fermix, :management_job, :complete], _measurements,
                    %{session_id: ^job_id}},
                   @ends_ms

    # Read after the event: the server emits it and stores the end in one step.
    {:ok, view} = Jobs.get(job_id, jobs)
    refute view["status"] == "running"
    view
  end

  defp view({:ok, view}, _job_id, _jobs), do: view
end
