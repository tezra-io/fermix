defmodule FermixChannels.Bench.Teardown do
  @moduledoc """
  Starts a benchmark environment a step at a time and stops it again, for
  `FermixChannels.Bench.Runner`, `FermixChannels.Bench.AdapterRunner` and
  `FermixChannels.Bench.Durable`.

  A step that raises stops what started before it, so a failed start leaves
  nothing running. A stop never raises, so it never replaces the failure that
  ended a run; a process that exits abnormally while it stops (a
  `terminate/2` that fails) is logged with its reason, and the run goes on.
  """

  require Logger

  @doc """
  Runs `start` on `acc`. If it raises, runs `stop` on `acc` (what started
  before this step) and reraises.
  """
  @spec step!(acc, (acc -> acc), (acc -> term())) :: acc when acc: term()
  def step!(acc, start, stop) when is_function(start, 1) and is_function(stop, 1) do
    start.(acc)
  rescue
    error ->
      stop.(acc)
      reraise error, __STACKTRACE__
  end

  @doc """
  Stops `pid` (`nil` is nothing to stop). A stop that exits is logged with its
  reason. A process stopped while its starter traps exits leaves that starter
  an exit message, which is taken here.
  """
  @spec stop_pid(pid() | nil) :: :ok
  def stop_pid(nil), do: :ok

  def stop_pid(pid) when is_pid(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid)
    flush_exit(pid)
  catch
    :exit, reason ->
      Logger.warning("benchmark process #{inspect(pid)} did not stop cleanly: #{inspect(reason)}")
      flush_exit(pid)
  end

  defp flush_exit(pid) do
    receive do
      {:EXIT, ^pid, _reason} -> :ok
    after
      0 -> :ok
    end
  end
end
