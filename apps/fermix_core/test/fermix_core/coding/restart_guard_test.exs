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
