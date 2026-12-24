defmodule FermixCore.Coding.Telemetry do
  @moduledoc """
  One content-free harness trace per interactive turn, and points for what
  outlives one: a notice, and a message between two sessions.
  """
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.Telemetry, as: HarnessTelemetry

  @outcomes Protocol.outcomes()

  @doc "A post-commit point, correlated by an opaque notice ID and revision."
  @spec notice(map(), atom()) :: :ok
  def notice(%{notice_id: id, revision: rev, executor_id: host} = d, phase)
      when is_atom(phase) and is_binary(id) and is_integer(rev) and is_binary(host) do
    meta = %{
      agent: "code",
      phase: phase,
      notice_id: id,
      revision: rev,
      executor_id: host,
      attempts: d[:attempts] || 0
    }

    :telemetry.execute([:fermix, :code, :notice], %{count: 1}, meta)
  end

  @doc """
  A point for each step of a message between two sessions, after the commit
  that made it: its IDs, never its words or a title.
  """
  @spec message(map()) :: :ok
  def message(%{message_id: id, state: state, waited_ms: waited} = point)
      when is_binary(id) and is_binary(state) and is_integer(waited) do
    meta =
      point
      |> Map.take([:message_id, :from_task, :to_task, :kind, :depth, :state])
      |> Map.put(:agent, "code")

    :telemetry.execute([:fermix, :code, :message], %{waited_ms: waited}, meta)
  end

  @spec metadata(map()) :: map()
  def metadata(%{turn_id: id, agent: vendor})
      when is_binary(id) and vendor in ~w(codex claude) do
    %{
      id: "code_" <> id,
      vendor: vendor,
      rail: "code",
      started_at: DateTime.utc_now(),
      origin_kind: "interactive"
    }
  end

  @spec start(map()) :: :ok
  def start(%{rail: "code"} = run), do: HarnessTelemetry.run_start(run)

  @spec finish(map(), String.t(), String.t() | nil) :: :ok
  def finish(%{rail: "code"} = run, status, reason)
      when status in @outcomes do
    record = Map.merge(run, %{completed_at: DateTime.utc_now(), status: status, reason: reason})

    if status == "completed",
      do: HarnessTelemetry.run_complete(record),
      else: HarnessTelemetry.run_error(record, reason || status)
  end
end
