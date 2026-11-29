defmodule FermixCore.Meetings.CaffeinateTest do
  # The darwin branch is proven through `caffeinate_args/1` and `guard/2`,
  # never by spawning the real binary: a test that starts it would hold the
  # machine awake for as long as it took CI to notice.
  #
  # async: false: one case asserts what the log does not hold.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog, only: [with_log: 1]

  alias FermixCore.Meetings.Caffeinate

  describe "start/2" do
    test "is inactive where there is nothing to keep awake" do
      assert Caffeinate.start({:bounded, 60}, os_type: {:unix, :linux}) == :inactive
      assert Caffeinate.start({:watch_pid, 42}, os_type: {:unix, :linux}) == :inactive
      assert Caffeinate.start({:bounded, 60}, os_type: {:win32, :nt}) == :inactive
    end

    test "refuses a mode that names no process and no bound" do
      assert_raise FunctionClauseError, fn ->
        Caffeinate.start({:watch_pid, 0}, os_type: {:unix, :linux})
      end

      assert_raise FunctionClauseError, fn ->
        Caffeinate.start({:bounded, 0}, os_type: {:unix, :linux})
      end
    end
  end

  # The guard a port that was just opened is, read once: a guard whose own
  # process ended before its pid could be read holds nothing, the answer a
  # platform with nothing to hold gives. `/usr/bin/true` and `/bin/cat` stand
  # in for the guard's process: neither holds the machine awake.
  describe "guard/2" do
    test "a guard process already gone when it is read holds nothing, in either mode" do
      for mode <- [{:watch_pid, 4242}, {:bounded, 60}] do
        Process.flag(:trap_exit, true)
        port = Port.open({:spawn_executable, "/usr/bin/true"}, [:binary, :exit_status])
        assert_receive {^port, {:exit_status, 0}}
        assert_receive {:EXIT, ^port, :normal}

        {answer, log} = with_log(fn -> Caffeinate.guard(port, mode) end)
        assert answer == :inactive, inspect(mode)
        assert log =~ expected_log(mode)
      end
    end

    test "a guard process that runs is held, by its pid, until stopped" do
      port = Port.open({:spawn_executable, "/bin/cat"}, [:binary, :exit_status])

      assert {:ok, %{port: ^port, os_pid: os_pid} = guard} =
               Caffeinate.guard(port, {:bounded, 60})

      assert is_integer(os_pid) and os_pid > 0
      assert Caffeinate.stop(guard) == :ok
    end
  end

  # The watched process ending first is the guard's own end, said nowhere;
  # a bounded guard that ends as it starts is a system tool that failed.
  defp expected_log({:watch_pid, _pid}), do: ~r/\A\z/
  defp expected_log({:bounded, _seconds}), do: ~r/caffeinate ended as it started/

  describe "caffeinate_args/1" do
    test "watch-pid mode ties the guard's life to the sidecar's" do
      assert Caffeinate.caffeinate_args({:watch_pid, 42}) == ["-dims", "-w", "42"]
    end

    test "bounded mode self-bounds in whole seconds" do
      assert Caffeinate.caffeinate_args({:bounded, 14_700}) == ["-dims", "-t", "14700"]
    end
  end

  test "stop/1 is a no-op for a guard that never started" do
    assert Caffeinate.stop(nil) == :ok
  end
end
