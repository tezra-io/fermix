defmodule FermixTestSupport.ConversationDrain do
  @moduledoc """
  Waits until a `ConversationStore`'s history writer has no durable step
  running or queued for one conversation: every write the store has taken for
  it has finished.

  The writer (`Memory.HistoryWriter`) starts a conversation's next step when
  the running one's task answers or ends, inside its own `handle_info/2`, so a
  list of its task supervisor's children taken once can miss one. This waits
  on the writer instead. It reads the conversation's running step from the
  writer's state, and waits for the writer to receive that step's answer or
  `:DOWN`, which a trace session of the caller's own reports (`:receive` on
  the writer, no VM-wide trace state). The writer handles that message before
  the next read of its state, which the next round makes, and starts the next
  step there. It waits for an event, never for time: each step within a bound
  of 10 s. A store with no Repo has no writer and nothing to wait for.
  """

  import ExUnit.Assertions, only: [flunk: 1]

  @step_wait_ms 10_000
  # More steps than any test queues for one conversation.
  @max_steps 1_000

  @doc "Returns once `store`'s writer has no durable step running or queued for `key`."
  @spec await(GenServer.server(), tuple()) :: :ok
  def await(store, key) when is_tuple(key) do
    pid = GenServer.whereis(store) || flunk("no conversation store #{inspect(store)} runs")

    case :sys.get_state(pid).writer do
      nil -> :ok
      writer -> await_writer(writer, key)
    end
  end

  defp await_writer(writer, key) do
    session = :trace.session_create(__MODULE__, self(), [])

    try do
      1 = :trace.process(session, writer, true, [:receive])
      await_steps(writer, key, @max_steps)
    after
      :trace.session_destroy(session)
      flush_trace(writer)
    end
  end

  defp await_steps(_writer, key, 0),
    do: flunk("#{inspect(key)} still had a durable step after #{@max_steps} of them")

  defp await_steps(writer, key, steps) do
    case Map.fetch(:sys.get_state(writer).queues, key) do
      :error ->
        :ok

      {:ok, %{task: %Task{ref: ref}}} ->
        await_end(writer, ref)
        await_steps(writer, key, steps - 1)
    end
  end

  defp await_end(writer, ref) do
    receive do
      {:trace, ^writer, :receive, {^ref, _result}} -> :ok
      {:trace, ^writer, :receive, {:DOWN, ^ref, :process, _task, _reason}} -> :ok
    after
      @step_wait_ms -> flunk("the conversation's durable step did not end in #{@step_wait_ms} ms")
    end
  end

  # The trace reports every message the writer received while it ran; none
  # of them is the caller's to read.
  defp flush_trace(writer) do
    receive do
      {:trace, ^writer, :receive, _message} -> flush_trace(writer)
    after
      0 -> :ok
    end
  end
end
