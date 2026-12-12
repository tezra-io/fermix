defmodule FermixCore.Tools.RunJobNow do
  @moduledoc """
  Trigger an immediate, out-of-band run of a scheduled job.
  """

  @behaviour FermixCore.Capabilities.Builtin.Tool

  alias FermixCore.Capabilities.Builtin.Tool
  alias FermixCore.Jobs.Registry
  alias FermixCore.Jobs.Scheduler
  alias FermixCore.Tools.JobRegistrySupport, as: Support

  @impl true
  def name, do: "run_job_now"

  @impl true
  def description do
    "Run a scheduled job immediately, out of band, without waiting for its next " <>
      "scheduled time. The run executes through the normal scheduled-job runner " <>
      "(same isolation, delivery, and confinement). A recurring job keeps its timed " <>
      "cadence; a one-off run now is done and does not fire again at its time. " <>
      "Use this to test a job or fulfil an on-demand request."
  end

  @impl true
  def parameters do
    %{
      type: "object",
      required: ["job_id"],
      properties: %{
        job_id: %{type: "string", description: "Scheduled job id to run now."}
      }
    }
  end

  @impl true
  def when_to_use do
    "Run a scheduled job right now (to test it or satisfy an immediate request); a recurring job keeps its schedule, a one-off is then done."
  end

  @impl true
  def examples do
    [%{args: %{"job_id" => "weather_abc"}, note: "run a job once, immediately"}]
  end

  @impl true
  def failure_modes do
    [
      %{tag: "missing_job_id", description: "job_id is absent or blank"},
      %{tag: "not_found", description: "job id does not exist"},
      %{tag: "not_runnable", description: "job is paused, disabled, or already completed"},
      %{tag: "expired", description: "job has passed its expiry"},
      %{tag: "already_running", description: "the job already has an active run"},
      %{tag: "runs_on_cues", description: "the job runs on cues, never by hand"}
    ]
  end

  @impl true
  def requires_setup, do: nil

  @impl true
  def category, do: :scheduling

  @impl true
  def execute(args, context) when is_map(args) and is_map(context) do
    Support.run(name(), context, fn -> do_execute(args, context) end)
  end

  # A job that names no tools asks the owner first after outside content
  # (`Support.confirm_every_tool/5`). The Scheduler's own claim comes after
  # their yes, and can still refuse a job that is running, paused or expired.
  defp do_execute(args, context) do
    with {:ok, job_id} <- Support.required_string(args, "job_id"),
         :ok <- Registry.check_run_now(job_id, repo: Support.repo(context)),
         {:ok, job, question} <- Support.job_access(job_id, context, :run_now),
         :ok <- Support.confirm_every_tool(question, job, :run_now, context) do
      run_now(job_id, context)
    else
      {:error, reason} when is_binary(reason) -> {:ok, Tool.error(reason)}
      {:error, reason} -> Support.error(reason)
    end
  end

  # Only the Scheduler's exit is the Scheduler being unavailable.
  defp run_now(job_id, context) do
    scheduler = Map.get(context, :scheduler, Scheduler)

    case Scheduler.run_now(scheduler, job_id) do
      {:ok, run} -> Support.success_json(Support.job_run_summary(run))
      {:error, reason} -> Support.error(reason)
    end
  catch
    :exit, reason -> {:ok, Tool.error("scheduler_unavailable: #{inspect(reason)}")}
  end
end
