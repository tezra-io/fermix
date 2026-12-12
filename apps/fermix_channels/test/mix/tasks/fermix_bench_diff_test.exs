defmodule Mix.Tasks.FermixBenchDiffTest do
  @moduledoc """
  What `mix fermix.bench.diff` (and `mix fermix.bench --compare`) prints and
  how it exits, read off `Reporter.compare/3` results.
  """

  use ExUnit.Case, async: false

  alias FermixCore.Bench.Reporter
  alias Mix.Tasks.Fermix.Bench.Diff

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(shell) end)
  end

  test "every comparison prints how many rows it judged, left unresolved and only reported" do
    report = report(%{"shared_text_minimal" => %{"agent_message" => 90, "prompt_context" => 3}})

    assert :ok = Diff.print_and_judge!(Reporter.compare(report, report))

    assert_received {:mix_shell, :info, ["Status: ok"]}

    assert_received {:mix_shell, :info,
                     [
                       "1 judged (0 regressions, 0 missing, 0 warnings), 1 unresolved, " <>
                         "0 informational, 0 new, across 2 measurements"
                     ]}
  end

  # Deliberate: a gate that judged nothing has not passed, informational rows
  # included, and the error says what there was instead.
  test "a comparison of informational scenarios alone fails as judging nothing" do
    report = report(%{"shared_fifo_contention" => %{"agent_mailbox" => 50}})

    assert_raise Mix.Error,
                 "benchmark comparison judged no stage (0 unresolved, 1 informational, 0 new)",
                 fn ->
                   Diff.print_and_judge!(Reporter.compare(report, report))
                 end
  end

  defp report(scenarios) do
    %{
      "version" => Reporter.version(),
      "scenarios" => Map.new(scenarios, fn {name, stages} -> {name, scenario(stages)} end)
    }
  end

  defp scenario(stages) do
    %{
      "messages_dispatched" => 10,
      "messages_processed" => 10,
      "shape" => Map.new(stages, fn {stage, _p50} -> {stage, 1} end),
      "stages" => Map.new(stages, fn {stage, p50} -> {stage, stats(p50)} end)
    }
  end

  defp stats(p50),
    do: %{"count" => 10, "p50_us" => p50, "p95_us" => p50, "resolution_us" => 1}
end
