defmodule FermixChannels.Bench.TeardownTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixChannels.Bench.Teardown

  defmodule FailingTerminate do
    @moduledoc false
    use GenServer

    @impl true
    def init(:ok), do: {:ok, :ok}

    @impl true
    def terminate(_reason, _state), do: raise("terminate failed")
  end

  # Defect: a process that exited abnormally while it stopped (a `terminate/2`
  # that failed, as a database's can during teardown) had its reason dropped,
  # so a broken teardown went silent.
  test "logs the reason of a stop that exits abnormally, and returns" do
    {:ok, pid} = GenServer.start(FailingTerminate, :ok)

    log = capture_log(fn -> assert Teardown.stop_pid(pid) == :ok end)

    refute Process.alive?(pid)

    # `GenServer.stop/1` exits with the process's reason and the call.
    assert log =~
             "benchmark process #{inspect(pid)} did not stop cleanly: " <>
               "{{%RuntimeError{message: \"terminate failed\"}"
  end
end
