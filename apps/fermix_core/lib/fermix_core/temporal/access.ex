defmodule FermixCore.Temporal.Access do
  @moduledoc """
  The one attended-owner predicate behind the whole temporal event family
  (MILESTONE_30 §12.1, §14).

  Both halves of every event tool's gate — the `advertise?/1` callback that
  decides what the model is offered and the `execute/2` check that decides what
  actually runs — call `attended_operator_turn?/1`. Two hand-rolled copies of
  four conditions drift; one predicate cannot.

  All four conditions must hold:

    * `source_trust == :operator` — the owner, not a guest;
    * not a delegated worker (`worker?/1`: `subagent_depth` and `skill_depth`
      each absent or `0`) — a top-level turn;
    * `computer_use_origin in [:interactive, :voice]` — an attended surface with
      a live owner. `TurnRunner.computer_use_origin/1` is the one resolver: its
      catch-all is `:interactive`, a live call is `:voice`, the turns nobody
      watches that its doc names (a background run among them) are
      `:unattended`, and a scheduled run omits the marker;
    * `harness_continuation_depth` absent or `0` — the owner typed this turn,
      rather than a synthesized coding-run notice re-entering their channel.

  Missing trust or origin fails closed: absence is never read as authority, and
  a malformed depth is never read as zero.

  Beside it, `owner_at_screen/1` is the one test both doors to the screen ask
  (computer use and the person's own browser tab): whether the owner is at the
  screen for the turn, which a call that ended and handed its tasks over to the
  chat takes away (M119 decision 8). It changes no other gate.
  """

  alias FermixCore.ComputerUse.Safety
  alias FermixCore.Realtime.HandedOverCalls

  @attended_origins [:interactive, :voice]

  @doc """
  Whether `context` is an attended, top-level, non-synthesized operator turn.
  """
  @spec attended_operator_turn?(map()) :: boolean()
  def attended_operator_turn?(context) when is_map(context) do
    Map.get(context, :source_trust) == :operator and
      Map.get(context, :computer_use_origin) in @attended_origins and
      not worker?(context) and
      top_level?(context, :harness_continuation_depth)
  end

  @doc """
  The one definition of a delegated worker, shared with `Harness.Authorization`
  and `Capabilities.AccessGate`: a `subagents` worker (`subagent_depth`) or a
  skill's (`skill_depth`; `Capabilities.Skill.invoke` keeps the parent turn's
  trust, origin and reply surface and raises only that depth), at any depth.
  Only an absent depth or `0` is a top-level turn; any other value, `nil`
  included, counts as a worker, so a malformed context can only narrow a gate.
  """
  @spec worker?(map()) :: boolean()
  def worker?(context) when is_map(context),
    do: delegated?(context, :subagent_depth) or delegated?(context, :skill_depth)

  defp delegated?(context, key) do
    case Map.fetch(context, key) do
      :error -> false
      {:ok, 0} -> false
      {:ok, _set} -> true
    end
  end

  @doc """
  Whether `context` may READ stored events (§12.1 read carve-out, owner
  decision 2026-08-03): every attended operator turn, plus an operator-created
  scheduled run — a cron job carries its creator's trust and omits the origin
  marker entirely, and a morning-brief job must be able to list events. Only
  `event_list` gates on this; the four mutating tools stay attended-only. A
  detached background run marks itself `:unattended` and is NOT a scheduled
  run; delegated workers and coding continuations stay excluded at any depth.
  """
  @spec operator_read_turn?(map()) :: boolean()
  def operator_read_turn?(context) when is_map(context) do
    attended_operator_turn?(context) or operator_scheduled_turn?(context)
  end

  defp operator_scheduled_turn?(context) do
    Map.get(context, :source_trust) == :operator and
      not Map.has_key?(context, :computer_use_origin) and
      not worker?(context) and
      top_level?(context, :harness_continuation_depth)
  end

  @doc """
  Whether the owner is at the screen for the turn in `context`: the one test
  both doors to the screen ask, `ComputerUse.SessionManager.ensure/3` for
  computer use and `Browser` for the person's own tab. Its surface is one its
  owner watches (`ComputerUse.Safety.host_start_allowed?/1`: a chat or a
  call), and the call it came from, if any, has not ended and handed its tasks
  over to the chat (`Realtime.HandedOverCalls`, by the turn's `voice_call_id`,
  which a skill's worker inherits). Otherwise `{:error, :unattended}` or
  `{:error, :handed_over}`.

  It asks nothing of who the turn is or how deep it runs: each door keeps its
  own rule for that, and `attended_operator_turn?/1` is unchanged by a
  hand-over. `:handed_over_calls` in `context` names another holder, a test's
  seam.
  """
  @spec owner_at_screen(map()) :: :ok | {:error, :unattended | :handed_over}
  def owner_at_screen(context) when is_map(context) do
    origin = Map.get(context, :computer_use_origin, :unattended)
    holder = Map.get(context, :handed_over_calls, HandedOverCalls)

    cond do
      not Safety.host_start_allowed?(origin) ->
        {:error, :unattended}

      HandedOverCalls.handed_over?(Map.get(context, :voice_call_id), holder) ->
        {:error, :handed_over}

      true ->
        :ok
    end
  end

  @doc """
  What a door to the screen answers a turn whose call handed it over
  (`owner_at_screen/1`), whichever door it asked.
  """
  @spec handed_over_refusal() :: String.t()
  def handed_over_refusal do
    "This action was not sent: the voice call this task came from has ended, and a task " <>
      "that goes on after its call no longer uses the screen, neither computer use nor the " <>
      "person's own browser tab. Do not retry, and do not try to reach the screen another " <>
      "way, through the shell, AppleScript or the browser tab. Finish what you can without " <>
      "it (the managed browser still works), and say in your reply what is left to do on " <>
      "the screen."
  end

  @doc """
  The refusal a gated tool returns to the model, naming the refused tool so the
  trace shows which call was denied.
  """
  @spec refusal(String.t()) :: String.t()
  def refusal(tool_name) when is_binary(tool_name) and tool_name != "" do
    "#{tool_name} is available only on an attended, top-level turn the owner is " <>
      "present for. Guest, scheduled, background, delegated, and coding-continuation " <>
      "runs cannot read or change stored events."
  end

  @doc """
  The refusal for the read-gated `event_list`, whose gate also admits
  operator-created scheduled runs.
  """
  @spec read_refusal(String.t()) :: String.t()
  def read_refusal(tool_name) when is_binary(tool_name) and tool_name != "" do
    "#{tool_name} is available only on an attended, top-level owner turn or in an " <>
      "operator-created scheduled run. Guest, background, delegated, and " <>
      "coding-continuation runs cannot read stored events."
  end

  # Absent means zero (an owner-typed turn carries no depth key at all); every
  # other value that is not the integer zero is treated as non-top-level, so a
  # malformed context can only narrow the gate, never widen it.
  defp top_level?(context, key) do
    case Map.get(context, key) do
      nil -> true
      0 -> true
      _deeper_or_malformed -> false
    end
  end
end
