defmodule FermixTestSupport.OneShot do
  @moduledoc """
  Runs a process that does its work once and ends, to its end.

  A monitor set after the start can come too late: a process that has already
  ended answers `:noproc`, whatever it ended with. The link of `start_link` is
  there from the start, so its exit always arrives here, with its reason.
  """
  import ExUnit.Assertions

  # A pass over a store on a busy runner; the wait ends with the process.
  @ends_ms 30_000

  @doc "Starts a process linked to the caller with `start` and waits until it has ended normally."
  @spec run!((-> GenServer.on_start())) :: :ok
  def run!(start) when is_function(start, 0) do
    trapped = Process.flag(:trap_exit, true)
    {:ok, pid} = start.()
    assert_receive {:EXIT, ^pid, reason}, @ends_ms
    Process.flag(:trap_exit, trapped)
    assert reason == :normal
    :ok
  end
end
