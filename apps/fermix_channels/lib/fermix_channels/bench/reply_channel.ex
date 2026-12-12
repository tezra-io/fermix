defmodule FermixChannels.Bench.ReplyChannel do
  @moduledoc """
  The local reply channel a shared benchmark scenario's turns run through.

  `send_part/1` is its send, and it accepts every part. `build_turn_result/1`
  is the turn-result callback the gateway attaches to each message
  (`FermixChannels.Gateway`): the gateway builds it in the process that
  ingests the message, and the queue invokes it once with the turn's terminal
  outcome. It sends that outcome to the ingesting process, under the message's
  id and stamped on the monotonic clock in microseconds, the clock every other
  benchmark stamp is read on.

  A test hands the runner another module with the same functions
  (`channel:`), to send a part the channel refuses or to attach no
  turn-result callback.
  """

  def build_text_reply(_message) do
    fn _text -> :ok end
  end

  def build_media_reply(_message) do
    fn _media_part -> :ok end
  end

  @spec send_part(term()) :: :ok
  def send_part(_part), do: :ok

  @spec build_turn_result(map()) :: (term() -> :ok)
  def build_turn_result(%{id: id}) when is_binary(id) do
    owner = self()

    fn outcome ->
      send(owner, {:bench_outcome, id, outcome, System.monotonic_time(:microsecond)})
      :ok
    end
  end
end
