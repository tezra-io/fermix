defmodule FermixCore.Coding.RestartGuardTest do
  # The tests assert which lines the guard logs, and that it logs no others.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.RestartGuard

  # The guard's retry cap, as `RestartGuard` defines it.
  @max_retries 30

  defmodule Flaky do
    # Each start takes the next answer from a script the test owns; an
    # empty script fails every start.
    def start_link(script: script) do
      case Agent.get_and_update(script, &next/1) do
        :start -> Supervisor.start_link([], strategy: :one_for_one)
        :fail -> {:error, :disk_full}
      end
    end

    defp next([answer | rest]), do: {answer, rest}
    defp next([]), do: {:fail, []}
  end

  test "a subsystem that cannot start logs once when it fails and once when it runs again" do
    script = start_supervised!({Agent, fn -> [:fail, :fail, :fail, :start] end})

    log =
      capture_log(fn ->
        guard = start_supervised!({RestartGuard, {Flaky, script: script}})
        for _ <- 1..3, do: assert(:retried = retry(guard))
        assert %{child: child} = :sys.get_state(guard)
        assert is_pid(child)
        assert :settled = settle(guard)
      end)

    assert [failing, running] = mentions(log)
    assert failing =~ "disk_full"
    assert running =~ "running again after 3 retries"
  end

  test "a subsystem that never starts stops retrying at its cap and says so once" do
    script = start_supervised!({Agent, fn -> [] end})

    log =
      capture_log(fn ->
        guard = start_supervised!({RestartGuard, {Flaky, script: script}})
        # Bounded well past the cap, so a guard without one fails here.
        retried = 1..(2 * @max_retries) |> Enum.map(fn _ -> retry(guard) end)
        assert Enum.count(retried, &(&1 == :retried)) == @max_retries
        assert %{stopped: :disk_full} = :sys.get_state(guard)
      end)

    assert [failing, stopped] = mentions(log)
    assert failing =~ "disk_full"
    assert stopped =~ "stays stopped until the engine restarts"
  end

  # The coding supervisor starts, then its first child fails in
  # `handle_continue` and the supervisor gives up: a start that succeeds is
  # no recovery until the subsystem has stayed up.
  test "a subsystem that starts and then fails each time stops retrying at its cap" do
    script = start_supervised!({Agent, fn -> List.duplicate(:start, 3 * @max_retries) end})

    log =
      capture_log(fn ->
        guard = start_supervised!({RestartGuard, {Flaky, script: script}})

        # Bounded well past the cap, so a guard without one fails here.
        retried =
          Enum.map(1..(2 * @max_retries), fn _ ->
            _ = exit_child(guard, :recovery_failed)
            retry(guard)
          end)

        assert Enum.count(retried, &(&1 == :retried)) == @max_retries
        assert %{stopped: :recovery_failed} = :sys.get_state(guard)
      end)

    assert [failing, stopped] = mentions(log)
    assert failing =~ "recovery_failed"
    assert stopped =~ "stays stopped until the engine restarts"
  end

  test "a subsystem that stays up for a cooldown after its retries is running again, and a later failure counts afresh" do
    script = start_supervised!({Agent, fn -> List.duplicate(:start, 8) end})

    log =
      capture_log(fn ->
        guard = start_supervised!({RestartGuard, {Flaky, script: script}})

        for _ <- 1..2 do
          assert :exited = exit_child(guard, :recovery_failed)
          assert :retried = retry(guard)
        end

        assert :settled = settle(guard)
        assert :exited = exit_child(guard, :disk_full)
        assert %{retries: 1} = :sys.get_state(guard)
      end)

    assert [failing, running, again] = mentions(log)
    assert failing =~ "recovery_failed"
    assert running =~ "running again after 2 retries"
    assert again =~ "disk_full"
  end

  # The child the guard runs ends with `reason`, as the guard sees it: an
  # exit signal it traps. The real child is ended after, and its own signal
  # finds the guard no longer watching it.
  defp exit_child(guard, reason) do
    case :sys.get_state(guard) do
      %{child: child} ->
        send(guard, {:EXIT, child, reason})
        _ = :sys.get_state(guard)
        Process.exit(child, :kill)
        :exited

      _ ->
        :idle
    end
  end

  # Delivers the guard's pending check that a started child stayed up, then
  # waits for the guard to handle it.
  defp settle(guard) do
    case :sys.get_state(guard) do
      %{settle: token} ->
        send(guard, {:settled, token})
        _ = :sys.get_state(guard)
        :settled

      _ ->
        :idle
    end
  end

  # Delivers the guard's pending retry by hand, then waits for the guard to
  # handle it.
  defp retry(guard) do
    case :sys.get_state(guard) do
      %{retry: token} ->
        send(guard, {:retry, token})
        _ = :sys.get_state(guard)
        :retried

      _ ->
        :idle
    end
  end

  defp mentions(log) do
    log
    |> String.split("\n", trim: true)
    |> Enum.filter(&String.contains?(&1, inspect(Flaky)))
  end
end
