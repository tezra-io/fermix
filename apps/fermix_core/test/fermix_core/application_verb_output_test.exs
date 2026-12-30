defmodule FermixCore.ApplicationVerbOutputTest do
  # A verb runs in the application master's group, which passes each print on to
  # `:user` and lives on when `:user` ends with a closed pipe (`fermix help |
  # head -1`): a print through it was never answered, so the verb never ended.
  use ExUnit.Case, async: true

  alias FermixCore.Application, as: CoreApplication

  test "a verb prints straight to stdout's own process and answers its own status" do
    {:ok, out} = StringIO.open("")
    assert ran(out, fn -> with :ok <- IO.puts("0.1.2"), do: 3 end) == 3
    assert StringIO.contents(out) == {"", "0.1.2\n"}
  end

  test "a verb whose output nobody reads any more ends as a closed pipe ends a program" do
    out = start_supervised!({Task, fn -> receive(do: ({:io_request, _, _, _} -> :gone)) end})
    assert ran(out, fn -> with :ok <- IO.puts("0.1.2"), do: 0 end) == 141
  end

  test "a verb started after its output's process ended says so the same way" do
    out = start_supervised!({Task, fn -> receive(do: (:end -> :ok)) end})
    ref = Process.monitor(out)
    send(out, :end)
    assert_receive {:DOWN, ^ref, :process, ^out, _reason}, 10_000
    assert ran(out, fn -> with :ok <- IO.puts("0.1.2"), do: 0 end) == 141
  end

  # Runs a verb as the packaged CLI does: under an application master that
  # hands every print on and never answers one itself.
  defp ran(out, verb) do
    master = start_supervised!({Task, fn -> pass_on(out) end}, id: :master)

    task =
      Task.async(fn ->
        Process.group_leader(self(), master)
        CoreApplication.run_verb(out, verb)
      end)

    Task.await(task, 10_000)
  end

  defp pass_on(out) do
    receive do
      message -> send(out, message)
    end

    pass_on(out)
  end
end
