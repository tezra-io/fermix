defmodule FermixCore.Coding.Telemetry do
  @moduledoc """
  One content-free harness trace per interactive turn, and points for what
  outlives one or belongs to none: a notice, a message between two sessions, a
  session asked for its recap, a terminal's requests turned on or off, and each
  request a terminal makes.
  """
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.Telemetry, as: HarnessTelemetry

  @outcomes Protocol.outcomes()
  # Of a terminal's request: what an app asked of a card and did not get, and all of them.
  @refusals [:answer_refused, :preview_refused]
  @request_states [:asked, :held, :answer_unconfirmed, :ended] ++ @refusals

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

  @doc """
  A point for each time a session was asked for its recap: what came of it and
  what the copy spent, never a word of the answer.
  """
  @spec recap(map(), non_neg_integer()) :: :ok
  def recap(%{task_id: id, state: state, attempt: attempt, tokens: tokens} = point, ms)
      when is_binary(id) and is_atom(state) and is_integer(attempt) and is_map(tokens) and
             is_integer(ms) do
    measured = %{
      duration_ms: ms,
      input_tokens: Map.get(tokens, :input, 0),
      cached_tokens: Map.get(tokens, :cached, 0),
      output_tokens: Map.get(tokens, :output, 0)
    }

    meta =
      point
      |> Map.take([:task_id, :vendor, :model, :state, :attempt])
      |> Map.merge(%{agent: "code", reason: word(point[:reason])})

    :telemetry.execute([:fermix, :code, :recap], measured, meta)
  end

  @doc """
  A point for each time a terminal's approval requests were turned on or off on
  this computer (`Coding.Executor.ClaudeTerminalSwitch`), or a look found that
  they must be off: how they stand now, whether the turn was refused or cut off,
  and the kind of reason, never a path or a word of Claude Code's.
  """
  @spec terminal_switch(
          :turn_on | :turn_off | :look,
          :on | :off | :not_working | :refused | :cut_off,
          term()
        ) :: :ok
  def terminal_switch(asked, outcome, reason)
      when asked in [:turn_on, :turn_off, :look] and
             outcome in [:on, :off, :not_working, :refused, :cut_off] do
    meta = %{agent: "code", asked: asked, outcome: outcome, reason: word(reason)}
    :telemetry.execute([:fermix, :code, :terminal_switch], %{count: 1}, meta)
  end

  @doc """
  A point for each step of a request for approval that a session makes in the
  owner's terminal, all with its `request_id`: `:asked` as it comes, `:held` once
  it has a card, `:answer_refused` for each answer of an app that was not taken and
  `:preview_refused` for each rule that one asked to read before and was not shown,
  `:answer_unconfirmed` where one was sent and nothing says yet that the CLI took it,
  and one `:ended`, with its outcome, or `:no_card` and why. Either refusal for a card
  nobody holds names no request. IDs and Fermix's own words: never what is asked, a path, or
  a word of the CLI's.
  """
  @spec terminal_request(map()) :: :ok
  def terminal_request(%{request_id: id, vendor: _, state: state, waited_ms: ms} = point)
      when (is_binary(id) or (is_nil(id) and state in @refusals)) and is_integer(ms) and
             state in @request_states do
    meta =
      point
      |> Map.take([:request_id, :vendor, :state, :task_id, :decision_id, :outcome, :by])
      |> Map.merge(%{agent: "code", reason: word(point[:reason])})

    :telemetry.execute([:fermix, :code, :terminal_request], %{waited_ms: ms}, meta)
  end

  # Fermix's own word for why, never what a fault carries with it.
  defp word(nil), do: nil
  defp word(reason) when is_atom(reason), do: reason
  defp word(reason) when is_tuple(reason) and is_atom(elem(reason, 0)), do: elem(reason, 0)
  defp word(_reason), do: :operation_failed

  @doc """
  What each event of a turn says of it: that it is the owner's own, or, with the `run` of its
  scope (`Coding.Home.Runs`), whose work it is. Then the run's session is its parent, and where
  the run came from is where the turn did.
  """
  @spec metadata(map(), map() | nil) :: map()
  def metadata(%{turn_id: id, agent: vendor}, run \\ nil)
      when is_binary(id) do
    Map.merge(
      %{
        id: "code_" <> id,
        vendor: Harnesses.fetch!(vendor).name(),
        rail: "code",
        started_at: DateTime.utc_now()
      },
      origin(run)
    )
  end

  defp origin(nil), do: %{origin_kind: "interactive"}

  defp origin(%{id: id, origin: %{kind: kind, session_id: session}}) when is_binary(id) do
    parent = HarnessTelemetry.session_id(id)
    %{parent_session: parent, origin_kind: kind, origin_session_id: session}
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
