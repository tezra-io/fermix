defmodule Mix.Tasks.Fermix.Bench.Diff do
  @moduledoc """
  Compare two Fermix benchmark JSON reports.

      mix fermix.bench.diff BASELINE.json CANDIDATE.json

  Both reports are held to their scenarios' shapes first
  (`FermixCore.Bench.Reporter.compare/3`). The task exits non-zero when the
  comparison is invalid (a report fails its shape, or the candidate lost a
  scenario of the baseline), when it fails (a regression, or a stage of the
  baseline missing from the candidate), and when it judged no stage at all:
  every row unresolved, informational or new, as a comparison of the
  informational scenarios alone is. A stage it cannot resolve is printed as
  `unresolved` with the reason. Every comparison prints how many rows it
  judged, left unresolved, only reported (`informational`) and found new.
  """

  use Mix.Task

  alias FermixCore.Bench.Reporter

  @shortdoc "Compare Fermix benchmark reports"

  @impl true
  def run(argv) do
    Mix.Task.run("loadpaths")

    case argv do
      [old_path, new_path] -> compare!(project_path(old_path), project_path(new_path))
      _other -> Mix.raise("usage: mix fermix.bench.diff OLD.json NEW.json")
    end
  end

  defp compare!(old_path, new_path) do
    case Reporter.compare_files(old_path, new_path) do
      {:ok, diff} -> print_and_judge!(diff)
      {:error, reason} -> Mix.raise("benchmark diff failed: #{inspect(reason)}")
    end
  end

  @doc """
  Prints a comparison (`Reporter.compare/3`) and raises unless its status is
  `:ok` or `:warn`. `mix fermix.bench --compare` judges with it too.
  """
  @spec print_and_judge!(map()) :: :ok
  def print_and_judge!(%{status: status} = diff) do
    Mix.shell().info("Status: #{status}")
    Enum.each(diff.problems, &Mix.shell().info("  invalid: #{&1}"))
    Mix.shell().info(summary_line(diff.summary))
    Enum.each(diff.rows, &Mix.shell().info(row_line(&1)))
    judge!(status, diff.summary)
  end

  defp judge!(status, _summary) when status in [:ok, :warn], do: :ok
  defp judge!(:fail, _summary), do: Mix.raise("benchmark regression detected")
  defp judge!(:invalid, _summary), do: Mix.raise("benchmark comparison invalid")

  defp judge!(:unresolved, summary) do
    Mix.raise(
      "benchmark comparison judged no stage (#{summary.unresolved} unresolved, " <>
        "#{summary.informational} informational, #{summary.new} new)"
    )
  end

  defp row_line(row) do
    "#{row.scenario}/#{row.stage}: p50 #{us(row.old_p50_us)} -> #{us(row.new_p50_us)} " <>
      "(p95 #{us(row.old_p95_us)} -> #{us(row.new_p95_us)}) #{row.status}" <> note(row.note)
  end

  defp us(nil), do: "-"
  defp us(value), do: "#{value}us"

  defp note(nil), do: ""
  defp note(text), do: " (#{text})"

  defp summary_line(summary) do
    "#{summary.judged} judged (#{summary.regressions} regressions, #{summary.missing} missing, " <>
      "#{summary.warnings} warnings), #{summary.unresolved} unresolved, " <>
      "#{summary.informational} informational, #{summary.new} new, " <>
      "across #{summary.measurements} measurements"
  end

  defp project_path(path) when is_binary(path) do
    case Path.type(path) do
      :absolute -> path
      _relative -> Path.join(project_root(), path)
    end
  end

  defp project_root do
    Mix.Project.project_file() |> Path.dirname()
  end
end
