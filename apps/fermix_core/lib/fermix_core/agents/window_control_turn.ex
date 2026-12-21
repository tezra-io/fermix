defmodule FermixCore.Agents.WindowControlTurn do
  @moduledoc """
  The turn a task runs as when a voice call raised it while controlling one
  window (M119 S2b, design section 12, "Core"): one `computer_task`, and no
  model of its own. Inside the task the planner model the owner chose may be
  asked once, for a command the matcher refused (`ComputerTask.Planning`).

  `from_message/1` answers it only for a trusted voice turn
  (`Agents.VoiceCall.from_message/1`: the voice channel at operator trust)
  whose map carries the scope's handle, `computer_task_scope`, which only
  `Realtime.CallTasks` sets, through `FermixChannels.Voice.Bridge`, while the
  call's window control is on. Every other turn, an ordinary hand-off of the
  same call included, is `:none` and runs as it does today.

  `TurnRunner.run/5` chooses it before anything of the owner's turn is
  composed, as it chooses a phone call's turn: no history is read, no prompt
  built and no compaction asked for. The turn runs the one operator-only
  capability, `Tools.ComputerTask`, through `Capability.execute/3`, the door
  every tool takes, with the instruction the owner said as its only argument
  and the handle in its context, never a model argument. The scope's own
  session is the one fence: a stale turn, a generation that moved or a scope
  that ended changes nothing there (`ComputerTask.Executor`).

  The reply is the outcome's checked sentence (`ComputerTask.Outcome`), a
  success or not, and nothing else is said: no per-click narration. Before
  it, the turn tells its call the outcome's codes on the raw stream callback,
  `{:computer_task, %{status, reason, planner}}`, so a window that went away
  can end control there; `planner` is who read the command (`:matcher` or
  the planner model's entry ID, `nil` when nothing read it).

  Traced as the hand-off it replaces: the call's delegation session
  (`turn_session_id`) under the call's id as `parent_session`, so the one
  exec event nests under the `voice_live` root. What it stores, and that it
  stores nothing else, is `TurnRunner.commit/4`'s.
  """

  alias FermixCore.Agents.ConversationKey
  alias FermixCore.Agents.VoiceCall
  alias FermixCore.Capabilities.Capability
  alias FermixCore.Tools.ComputerTask

  @typedoc "The `computer_task` codes a call reads beside the sentence."
  @type codes :: %{status: atom(), reason: atom() | nil, planner: :matcher | String.t() | nil}

  @doc """
  The trusted voice context of a window task, or `:none` for every other
  turn. Raises, as `VoiceCall.from_message/1` does, on a malformed map that
  cleared the trust gate.
  """
  @spec from_message(map()) :: {:ok, VoiceCall.t()} | :none
  def from_message(msg) when is_map(msg), do: window_task(VoiceCall.from_message(msg))

  defp window_task({:ok, %{computer_task_scope: %{}} = voice_call}), do: {:ok, voice_call}
  defp window_task({:ok, _ordinary}), do: :none
  defp window_task(:none), do: :none

  @doc """
  The context the task runs under: the call's delegation session and the
  call as its parent, the operator's voice origin (`origin`, read by
  `TurnRunner.computer_use_origin/1`), the call whose hand-over ends its
  screen, and the scope's handle.
  """
  @spec context(map(), VoiceCall.t(), atom()) :: map()
  def context(msg, %{computer_task_scope: %{} = handle} = voice_call, origin)
      when is_atom(origin) do
    %{
      agent_name: "main",
      session_id: voice_call.turn_session_id,
      parent_session: voice_call.call_id,
      conversation_key: ConversationKey.from(msg),
      channel: msg.channel,
      source_channel: msg.channel,
      source_trust: msg.source_trust,
      computer_use_origin: origin,
      voice_call_id: voice_call.call_id,
      computer_task_scope: handle
    }
  end

  @doc """
  Run the task once and answer its sentence, after telling `tell` (the raw
  stream callback, `nil` on a surface that streams nothing) the outcome's
  codes.
  """
  @spec run(String.t(), map(), (term() -> term()) | nil) :: String.t()
  def run(instruction, %{computer_task_scope: %{}} = context, tell)
      when is_binary(instruction) and (is_function(tell, 1) or is_nil(tell)) do
    {:ok, result} =
      Capability.execute(ComputerTask.capability(), %{"instruction" => instruction}, context)

    :ok = tell_codes(tell, Map.get(result, :computer_task))
    sentence(result)
  end

  # A call held or refused before the tool ran carries no codes, and a
  # surface that streams nothing is told nothing.
  defp tell_codes(tell, %{status: _status} = codes) when is_function(tell, 1) do
    tell.({:computer_task, codes})
    :ok
  end

  defp tell_codes(_tell, _codes), do: :ok

  defp sentence(%{success: true, output: output}) when is_binary(output), do: output
  defp sentence(%{success: false, error: error}) when is_binary(error), do: error
end
