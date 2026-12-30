defmodule FermixCore.Realtime.HandedOverCalls do
  @moduledoc """
  The calls whose running tasks were handed over to the chat as they ended
  (M119 decision 8): no turn of such a call reaches the screen any more.

  **Why this exists.** A task of a GPT-Live or Grok call in the chat that is
  still running as the call ends is handed to `FermixChannels.Voice.Detached`
  and finishes into the chat (M56 §4.6). Its turn stays a voice turn: its
  origin, record, history and taint stamp all read it as one
  (`TurnRunner.computer_use_origin/1`), because that is where it came from. But
  nobody is on the call any more to watch the screen or stop it, so from the
  hand-over on no turn of it reaches the screen: neither computer use nor the
  person's own browser tab. `Detached` holds the call here as it adopts the
  call's first task, before it answers, and lets the call go when the call's
  last adopted task ends, unless it stopped that task (**Bounded**, below).
  `Temporal.Access.owner_at_screen/1`, the one test
  both doors to the screen ask, reads it. Nothing else about a task changes:
  its reply, its record and its cancellation are its owner's as before.

  **What is held.** A call, by its `call_id`: the id each turn of the call
  carries in its loop context as `voice_call_id`, and so does a skill's
  worker under such a turn, which inherits its parent's context. A typed turn
  carries none, and a task on a live call carries a call that is not held.

  **In memory only.** A hold lasts as long as this process. If it restarts,
  every hold is lost (its supervisor restarts it alone, and `Detached` does not
  hold again), and the turns of those calls reach the screen again. `hold/2`
  on a process that is not running answers `{:error, :not_running}`: nothing
  was recorded, so `Detached` refuses the task and the call cancels it. Reading
  or letting go while it is not running finds nothing held, which is all there
  is then.

  **Bounded.** One entry per held call, at most `max_holds/0`. Its owner holds
  the calls of the tasks it keeps at once, eight at most, and lets each go as
  its last task ends, unless it stopped that task, whose call it leaves held,
  since a skill's worker under the stopped turn ends a moment later. So past
  the bound the oldest entry goes, logged: a call whose last task was stopped,
  a hold that landed after its `hold/2` stopped waiting, or one whose owner
  died before letting it go. No call id comes twice, so a call left held
  holds no later call.

  It runs beside its writer, under `FermixChannels.Voice.Supervisor`, so it is
  up wherever a call can be handed over; it is a core module because core
  reads it.
  """

  use GenServer

  require Logger

  @max_holds 64

  # The exits of a call to a process that is not running, or is stopping.
  @not_running [:noproc, :normal, :shutdown]

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "The most calls held at once."
  @spec max_holds() :: pos_integer()
  def max_holds, do: @max_holds

  @doc """
  Hold `call_id`: from the moment this answers `:ok`, no turn of the call
  reaches the screen (`handed_over?/2`). `{:error, :not_running}` when there
  is no process to record it.
  """
  @spec hold(String.t(), GenServer.server()) :: :ok | {:error, :not_running}
  def hold(call_id, server \\ __MODULE__) when is_binary(call_id) and call_id != "" do
    GenServer.call(server, {:hold, call_id})
  catch
    :exit, {reason, _call} when reason in @not_running -> {:error, :not_running}
  end

  @doc "Let `call_id` go: its last task has ended. Letting go a call not held is a no-op."
  @spec release(String.t(), GenServer.server()) :: :ok
  def release(call_id, server \\ __MODULE__) when is_binary(call_id) and call_id != "" do
    GenServer.call(server, {:release, call_id})
  catch
    :exit, {reason, _call} when reason in @not_running -> :ok
  end

  @doc """
  Whether `call_id` handed its tasks over to the chat as it ended. A turn
  that came from no call (`nil`) was handed over by none.
  """
  @spec handed_over?(String.t() | nil, GenServer.server()) :: boolean()
  def handed_over?(call_id, server \\ __MODULE__)

  def handed_over?(nil, _server), do: false

  def handed_over?(call_id, server) when is_binary(call_id) do
    GenServer.call(server, {:handed_over?, call_id})
  catch
    :exit, {reason, _call} when reason in @not_running -> false
  end

  @impl true
  def init(opts) do
    {:ok, %{holds: %{}, next: 0, max_holds: Keyword.get(opts, :max_holds, @max_holds)}}
  end

  @impl true
  def handle_call({:hold, call_id}, _from, state), do: {:reply, :ok, put_hold(state, call_id)}

  def handle_call({:release, call_id}, _from, state),
    do: {:reply, :ok, %{state | holds: Map.delete(state.holds, call_id)}}

  def handle_call({:handed_over?, call_id}, _from, state),
    do: {:reply, Map.has_key?(state.holds, call_id), state}

  # Each hold carries the order it came in, so the bound drops the oldest.
  defp put_hold(state, call_id) do
    holds = Map.put_new(state.holds, call_id, state.next)
    evict_oldest(%{state | holds: holds, next: state.next + 1})
  end

  defp evict_oldest(%{holds: holds, max_holds: max} = state) when map_size(holds) <= max,
    do: state

  defp evict_oldest(%{holds: holds} = state) do
    {call_id, _order} = Enum.min_by(holds, fn {_call_id, order} -> order end)

    Logger.warning(
      "voice: the hand-over hold on call #{call_id} was never let go; " <>
        "it is dropped to keep within #{state.max_holds} holds"
    )

    %{state | holds: Map.delete(holds, call_id)}
  end
end
