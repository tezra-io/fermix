defmodule FermixCore.Coding.Telemetry do
  @moduledoc "One content-free harness trace per interactive turn, including a review."
  alias FermixCore.Harness.Telemetry, as: HarnessTelemetry

  @spec metadata(map()) :: map()
  def metadata(%{turn_id: id, agent: vendor, action: intent})
      when is_binary(id) and vendor in ~w(codex claude) do
    %{
      id: "code_" <> id,
      vendor: vendor,
      rail: "code",
      started_at: DateTime.utc_now(),
      origin_kind: if(intent == "review_once", do: "review", else: "interactive")
    }
  end

  @spec start(map()) :: :ok
  def start(%{rail: "code"} = run), do: HarnessTelemetry.run_start(run)

  @spec finish(map(), String.t(), String.t() | nil) :: :ok
  def finish(%{rail: "code"} = run, status, reason)
      when status in ~w(completed failed interrupted unknown) do
    record = Map.merge(run, %{completed_at: DateTime.utc_now(), status: status, reason: reason})

    if status == "completed",
      do: HarnessTelemetry.run_complete(record),
      else: HarnessTelemetry.run_error(record, reason || status)
  end
end
