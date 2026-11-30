defmodule FermixTestSupport.ConversationDrain do
  @moduledoc """
  Waits until a `ConversationStore` has no durable step running or queued for
  one conversation: every write the store has taken for it has finished.

  A step queued behind another starts in the store's `handle_info/2` for the
  running one's `:DOWN`, not inside the call that took it, so a list of the
  writers' supervisor's children taken once can miss it. This waits on the
  store instead. It reads the conversation's running step from the store's
  state, and waits for the store to receive that step's `:DOWN`, which a trace
  session of the caller's own reports (`:receive` on the store, no VM-wide
  trace state). The store handles that `:DOWN` before the next read of its
  state, which the next round makes, and starts the next step there. It
  waits for an event, never for time: each `:DOWN` within a bound of 10 s.
  """

  import ExUnit.Assertions, only: [flunk: 1]

  @step_wait_ms 10_000
  # More steps than any test queues for one conversation.
  @max_steps 1_000

  @doc "Returns once `store` has no durable step running or queued for `key`."
  @spec await(GenServer.server(), tuple()) :: :ok
  def await(store, key) when is_tuple(key) do
    pid = GenServer.whereis(store) || flunk("no conversation store #{inspect(store)} runs")
    session = :trace.session_create(__MODULE__, self(), [])

    try do
      1 = :trace.process(session, pid, true, [:receive])
      await_steps(pid, key, @max_steps)
    after
      :trace.session_destroy(session)
      flush_trace(pid)
    end
  end

  defp await_steps(_pid, key, 0),
    do: flunk("#{inspect(key)} still had a durable step after #{@max_steps} of them")

  defp await_steps(pid, key, steps) do
    case Map.fetch(:sys.get_state(pid).durable, key) do
      :error ->
        :ok

      {:ok, %{ref: ref}} ->
        await_down(pid, ref)
        await_steps(pid, key, steps - 1)
    end
  end

  defp await_down(pid, ref) do
    receive do
      {:trace, ^pid, :receive, {:DOWN, ^ref, :process, _step, _reason}} -> :ok
    after
      @step_wait_ms -> flunk("the conversation's durable step did not end in #{@step_wait_ms} ms")
    end
  end

  # The trace reports every message the store received while it ran; none of
  # them is the caller's to read.
  defp flush_trace(pid) do
    receive do
      {:trace, ^pid, :receive, _message} -> flush_trace(pid)
    after
      0 -> :ok
    end
  end
end
