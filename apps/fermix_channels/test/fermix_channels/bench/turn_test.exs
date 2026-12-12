defmodule FermixChannels.Bench.TurnTest do
  @moduledoc """
  The turn barrier (`FermixChannels.Bench.Turn`) against the real gateway and
  queue, around a stand-in agent and turn runner that end a turn the ways the
  benchmark's own provider never does.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixChannels.Bench.InvalidRun
  alias FermixChannels.Bench.ReplyChannel
  alias FermixChannels.Bench.Turn
  alias FermixChannels.Gateway.Message
  alias FermixChannels.Gateway.Queue
  alias FermixCore.Memory.ConversationStore

  @reply {:text, "bench final"}

  defmodule StubAgent do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, :ok, opts)

    @impl true
    def init(:ok), do: {:ok, nil}

    @impl true
    def handle_call({:checkout_turn_state, _msg}, _from, state),
      do: {:reply, {:ok, %{}, :hit}, state}
  end

  # Its turn's task dies before it replies.
  defmodule CrashingRunner do
    def run(_msg, _turn_state, _deliver), do: exit(:bench_turn_test_crash)
    def commit(_msg, _turn_state, _response, _tokens), do: :ok
    def error_reply(_reason), do: "error reply"
  end

  # Its turn replies, and its commit trims the conversation, so the queue also
  # sends the trim notice: one part more than the reply.
  defmodule CompactingRunner do
    def run(_msg, _turn_state, _deliver), do: {:ok, "bench final", 0}
    def commit(_msg, _turn_state, _response, _tokens), do: :compacted
    def error_reply(_reason), do: "error reply"
  end

  # A channel that attaches no turn-result callback, as a real adapter does.
  defmodule NoOutcomeChannel do
    defdelegate build_text_reply(message), to: ReplyChannel
    defdelegate build_media_reply(message), to: ReplyChannel
    defdelegate send_part(part), to: ReplyChannel
  end

  # Red case: the queue answers a crashed turn from two processes of its own,
  # the error reply from one and `{:failed, {:crashed, _}}` from another, in
  # either order; the barrier judged the first to arrive.
  test "a turn whose task crashes is reported as crashed, whichever report arrives first" do
    env = start_env!(CrashingRunner, ReplyChannel)

    log =
      capture_log(fn ->
        error =
          assert_raise InvalidRun, fn ->
            Turn.await!(env, dispatch!(env), %{reply: @reply, outcome: {:completed}})
          end

        assert %{scenario: "turn_test", reason: :turn_crashed} = error
        assert error.detail =~ ":bench_turn_test_crash"
      end)

    assert log =~ "bench_turn_test_crash"
  end

  # A channel end-to-end turn expects no outcome, as a real adapter attaches no
  # turn-result callback, so its task's crash shows only as the queue's reply,
  # sent from outside the task, and the task, which sent nothing of its own,
  # is never monitored: it is judged `:no_reply`, and its detail says why the
  # crash is not seen. Red case: the detail read as a turn that merely sent
  # nothing.
  test "a turn whose task ends without a reply of its own is reported as such" do
    env = start_env!(CrashingRunner, NoOutcomeChannel)

    capture_log(fn ->
      error =
        assert_raise InvalidRun, fn ->
          Turn.await!(env, dispatch!(env), %{reply: @reply, outcome: :none})
        end

      assert %{reason: :no_reply} = error
      assert error.detail =~ "Sorry, I encountered an error processing your message."

      assert error.detail =~
               "as it does for a task that died or never started; which is not seen here: " <>
                 "the turn expects no outcome, its channel having no turn-result callback, " <>
                 "and its task, having sent nothing of its own, was never monitored"
    end)
  end

  # Red case: the barrier read the first part and let the rest go.
  test "a finished turn that sent a part beyond its scenario's makes the run invalid" do
    env = start_env!(CompactingRunner, ReplyChannel)

    error =
      assert_raise InvalidRun, fn ->
        Turn.await!(env, dispatch!(env), %{reply: @reply, outcome: {:completed}})
      end

    assert %{reason: :wrong_reply} = error
    assert error.detail =~ "Trimmed older conversation history"
  end

  defp dispatch!(env) do
    chat_id = "turn-test-#{System.unique_integer([:positive])}"

    Turn.dispatch!(env, %Message{
      id: "turn-test-#{System.unique_integer([:positive])}",
      content: "hello",
      sender: "bench",
      channel: "cli",
      chat_id: chat_id,
      reply_target: chat_id,
      metadata: %{}
    })
  end

  defp start_env!(runner, channel) do
    unique = System.unique_integer([:positive])
    store = :"turn_test_store_#{unique}"
    queue = :"turn_test_queue_#{unique}"
    supervisor = start_supervised!({Task.Supervisor, []})
    start_supervised!({ConversationStore, name: store, repo: nil})
    agent = start_supervised!(StubAgent)

    start_supervised!(
      {Queue,
       name: queue,
       main_agent: agent,
       turn_runner: runner,
       conversation_store: store,
       task_supervisor: supervisor}
    )

    %{
      name: "turn_test",
      channel: channel,
      queue: queue,
      conversation_store: store,
      send: fn _message, part -> channel.send_part(part) end
    }
  end
end
