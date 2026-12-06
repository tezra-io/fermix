defmodule Mix.Tasks.Fermix.Bench do
  @moduledoc """
  Run deterministic Fermix latency benchmarks.

  Captures per-stage p50/p95/p99 for each scenario and writes a JSON report.

      mix fermix.bench --list                                # show scenarios
      mix fermix.bench --output bench/before.json            # capture a baseline
      mix fermix.bench --runs 5 --output bench/after.json    # stable gating capture
      mix fermix.bench.diff bench/before.json bench/after.json

  For a trustworthy regression gate pass `--runs N`: the report is the
  median-merge of N back-to-back passes, which collapses the run-to-run
  variance a single pass shows on the parallel-contention scenarios. Every pass
  is held to its scenarios' shapes before the merge, and a pass that differs
  from the first fails the run (`FermixCore.Bench.Reporter.aggregate/1`). The
  gate (`mix fermix.bench.diff`, or `--compare`) compares the p50 median with
  absolute floors, and reports a stage it cannot resolve as unresolved; it
  exits non-zero on a regression, a stage the baseline has and the candidate
  lost, a report that fails its shape, or a comparison that judged nothing (a
  comparison of the informational scenarios alone judges nothing). A stage a
  turn records more than once is reported and never judged; the summary says
  how many rows were judged, unresolved, informational and new.

  `FERMIX_HOME` is never read: the run makes a home of its own before the
  configuration is read, boots what a turn needs from an engine, and removes
  both when it ends (`FermixChannels.Bench.Boot`). A turn that does not end as
  its scenario defines fails the run (`FermixChannels.Bench.InvalidRun`), a
  report that cannot be written fails it too, and the task exits non-zero.
  """

  use Mix.Task

  alias FermixChannels.Bench.Boot
  alias FermixChannels.Bench.Runner
  alias FermixCore.Bench.Reporter
  alias Mix.Tasks.Fermix.Bench.Diff

  @shortdoc "Run Fermix latency benchmarks"

  @switches [
    scenarios: :string,
    samples: :integer,
    warmup: :integer,
    output: :string,
    compare: :string,
    runs: :integer,
    list: :boolean
  ]

  @impl true
  def run(argv) do
    Mix.Task.run("loadpaths")

    {opts, _args, invalid} = OptionParser.parse(argv, strict: @switches)
    raise_on_invalid_options(invalid)

    if Keyword.get(opts, :list, false) do
      print_scenarios()
    else
      run_in_own_home(opts)
    end
  end

  defp run_in_own_home(opts) do
    Boot.with_home(fn ->
      # `:noop` would mean the configuration was read before this home existed.
      :ok = Mix.Task.run("app.config")
      Boot.with_engine(fn -> run_bench(opts) end)
    end)
  end

  defp run_bench(opts) do
    runs = max(Keyword.get(opts, :runs, 1), 1)
    compare_path = opts |> Keyword.get(:compare) |> project_path()
    output = opts |> Keyword.get(:output, "bench/current.json") |> project_path()

    # Capture each pass WITHOUT writing (output: nil returns the report instead of
    # persisting), median-merge the passes in the order they ran, then write the
    # aggregate once with the real output path threaded back so `--compare` and
    # the summary find it.
    base_opts = opts |> runner_opts() |> Keyword.put(:output, nil)
    passes = Enum.map(1..runs, fn _pass -> run_pass!(base_opts) end)

    case Reporter.aggregate(passes) do
      {:ok, report} ->
        report = put_in(report, ["config", "output"], output)
        write_report!(report, output)
        print_result(report, compare_path)

      {:error, problems} ->
        Mix.raise("benchmark passes cannot be merged:\n  " <> Enum.join(problems, "\n  "))
    end
  end

  defp run_pass!(base_opts) do
    case Runner.run(base_opts) do
      {:ok, report} -> Reporter.to_document(report)
      {:error, reason} -> Mix.raise("benchmark failed: #{inspect(reason)}")
    end
  end

  # `--compare` reads the report back from this path, so a failed write must
  # stop the run: a file already there would be compared in its place.
  defp write_report!(report, output) do
    case Reporter.write_json(report, output) do
      :ok ->
        :ok

      {:error, reason} ->
        Mix.raise("benchmark report not written to #{output}: #{inspect(reason)}")
    end
  end

  defp runner_opts(opts) do
    []
    |> maybe_put(:scenarios, parse_scenarios(Keyword.get(opts, :scenarios)))
    |> maybe_put(:samples, Keyword.get(opts, :samples))
    |> maybe_put(:warmup, Keyword.get(opts, :warmup))
    |> maybe_put(:output, opts |> Keyword.get(:output, "bench/current.json") |> project_path())
  end

  defp parse_scenarios(nil), do: nil

  defp parse_scenarios(value) do
    value
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
  end

  defp print_result(report, nil), do: print_summary(report)

  defp print_result(report, compare_path) when is_binary(compare_path) do
    print_summary(report)

    case Reporter.compare_files(compare_path, report["config"]["output"]) do
      {:ok, diff} -> Diff.print_and_judge!(diff)
      {:error, reason} -> Mix.raise("benchmark compare failed: #{inspect(reason)}")
    end
  end

  defp print_summary(report) do
    config = report["config"]
    Mix.shell().info("Fermix benchmark complete")
    Mix.shell().info("git: #{report["git_sha"]}")

    Mix.shell().info(
      "provider: #{config["provider_mode"]} #{inspect(config["provider_adapters"])} " <>
        "trace writes: #{config["trace_writes_enabled"]} runs: #{config["runs"]}"
    )

    report["scenarios"]
    |> Enum.sort()
    |> Enum.each(fn {name, scenario} ->
      Mix.shell().info(scenario_line(name, scenario))
      print_stage_summary(scenario["stages"])
    end)
  end

  defp scenario_line(name, scenario) do
    "#{name}: dispatched=#{scenario["messages_dispatched"]} " <>
      "processed=#{scenario["messages_processed"]} " <>
      "window=#{scenario["wall_time_us"]}us " <>
      "throughput=#{scenario["throughput_messages_per_second"]}/s"
  end

  defp print_stage_summary(stages) do
    stage_order = Runner.stage_order()

    stages
    |> Enum.sort_by(fn {stage, _stats} -> {stage_index(stage, stage_order), stage} end)
    |> Enum.each(fn {stage, stats} ->
      Mix.shell().info(
        "  #{stage}: p50=#{stats["p50_us"]}us p95=#{stats["p95_us"]}us " <>
          "p99=#{stats["p99_us"]}us n=#{stats["count"]} resolution=#{stats["resolution_us"]}us"
      )
    end)
  end

  # A stage split into its operations (`memory_message.2`) sorts where its
  # event does.
  defp stage_index(stage, stage_order) do
    [event_stage | _operation] = String.split(stage, ".", parts: 2)
    Enum.find_index(stage_order, &(&1 == event_stage)) || length(stage_order)
  end

  defp print_scenarios do
    Mix.shell().info("Available benchmark scenarios:")
    Enum.each(Runner.list_scenarios(), &Mix.shell().info("  #{&1}"))
  end

  defp raise_on_invalid_options([]), do: :ok
  defp raise_on_invalid_options(invalid), do: Mix.raise("invalid options: #{inspect(invalid)}")

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp project_path(nil), do: nil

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
