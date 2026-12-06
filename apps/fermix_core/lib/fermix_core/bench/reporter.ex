defmodule FermixCore.Bench.Reporter do
  @moduledoc """
  JSON reporting, validation, median merge and median (p50) regression
  comparison for Fermix benchmark reports.

  Every function here but `write_json/2` reads a report as its JSON file holds
  it, with string keys (`to_document/1` turns an in-memory report into that).
  A report is version 2: each scenario carries its `shape`, the samples each
  of its stages records per processed turn, and every stage's statistics carry
  the `resolution_us` its source was read at. `validate/1` holds a report to its
  shape; `aggregate/1` and `compare/3` validate what they are given first and
  never merge or judge a pass that fails it.

  The gate compares the **p50 (median)** of each stage, not p95. The median over
  the hundreds of samples each scenario collects is stable run-to-run, whereas
  the p95 tail is dominated by OS-scheduling and cache jitter.

  A stage the gate cannot resolve is reported `:unresolved`, never `:ok`. It
  cannot resolve a stage whose baseline median is under `min_significant_us`,
  or whose baseline median moved by `fail_ratio` would stay under the larger of
  `min_delta_us` (run-to-run noise) and the stage's source resolution (1,000 µs
  for a source that reports whole milliseconds). Such a stage still fails when
  its median grew past `fail_ratio` and by twice that floor: a regression large
  enough to see is never hidden.

  Only a stage a turn records once is judged: one a turn records more than
  once (its `shape` count above 1) pools several operations, its median falls
  on whichever holds the middle sample, and it is reported `:info`. So are the
  stages of the informational scenarios: the contention and throughput ones,
  and the durable ones, whose medians follow the disk. A stage only the
  candidate has is `:new`. None of these rows counts toward the verdict.

  The comparison's status is, in order: `:invalid` (either report fails its
  shape, or a scenario of the baseline is missing from the candidate), `:fail`
  (a regression, or a stage of the baseline missing from the candidate),
  `:warn`, `:unresolved` (no row was judged: each was unresolved, informational
  or new), `:ok`. `:ok` says only that every judged row passed; the summary
  says how many rows were judged, unresolved, informational and new.
  Deliberately, a comparison that judged no row fails the gate, a comparison
  of informational scenarios alone among them: a gate that judged nothing has
  not passed.
  """

  @version 2

  # Scenarios whose latency is not the engine's alone are informational trend
  # data, not a pass/fail latency gate: their rows are reported with an `:info`
  # status and never count toward the verdict.
  #
  #   * The parallel-contention / throughput scenarios measure chaotic queueing
  #     latency that swings several-fold between runs even median-merged
  #     (`--runs N`).
  #   * The durable scenarios sync each chat row to disk, so a capture follows
  #     the disk: on unchanged code a whole scenario reads two to three times
  #     slower while the disk is busy, for longer than a five-pass median
  #     covers.
  @informational_scenarios ~w(shared_fifo_contention shared_multi_conv_throughput
                              durable_text_minimal durable_text_with_tools)

  @default_warn_ratio 0.20
  @default_fail_ratio 0.50
  # Below this baseline median a stage is past the timer's reliable run-to-run
  # resolution, so the gate cannot tell a regression from jitter there.
  @default_min_significant_us 20
  # A median move smaller than this (µs) is within measurement noise.
  @default_min_delta_us 10

  @spec version() :: pos_integer()
  def version, do: @version

  @doc "The report as its JSON file holds it: string keys, JSON values."
  @spec to_document(map()) :: map()
  def to_document(report) when is_map(report), do: report |> Jason.encode!() |> Jason.decode!()

  @spec write_json(map(), String.t()) :: :ok | {:error, term()}
  def write_json(report, path) when is_map(report) and is_binary(path) do
    path
    |> Path.dirname()
    |> File.mkdir_p()
    |> case do
      :ok -> File.write(path, Jason.encode_to_iodata!(report, pretty: true))
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Holds a report to its version and every scenario to its shape: at least one
  turn processed, every turn dispatched processed, every stage of the shape
  present with exactly its per-turn count times the turns processed, and no
  stage outside it. Returns each problem as a sentence that names it.
  """
  @spec validate(map()) :: :ok | {:error, [String.t()]}
  def validate(%{"version" => @version, "scenarios" => scenarios})
      when is_map(scenarios) and map_size(scenarios) > 0 do
    scenarios
    |> Enum.sort()
    |> Enum.flat_map(fn {name, scenario} -> scenario_problems(name, scenario) end)
    |> verdict()
  end

  def validate(%{"version" => @version}), do: {:error, ["the report holds no scenario"]}

  def validate(%{"version" => version}) do
    {:error,
     [
       "the report is version #{inspect(version)} and this harness reads version #{@version}: " <>
         "capture it again"
     ]}
  end

  def validate(_report), do: {:error, ["not a benchmark report: it carries no version"]}

  @doc "`validate/1` for one scenario of a report."
  @spec validate_scenario(String.t(), map()) :: :ok | {:error, [String.t()]}
  def validate_scenario(name, scenario) when is_binary(name) and is_map(scenario) do
    name |> scenario_problems(scenario) |> verdict()
  end

  defp verdict([]), do: :ok
  defp verdict(problems), do: {:error, problems}

  defp scenario_problems(name, %{
         "messages_dispatched" => dispatched,
         "messages_processed" => processed,
         "shape" => shape,
         "stages" => stages
       })
       when is_integer(dispatched) and is_integer(processed) and is_map(shape) and
              is_map(stages) do
    turn_problems(name, dispatched, processed) ++
      shape_problems(name, shape, stages, processed) ++ unexpected_stages(name, shape, stages)
  end

  defp scenario_problems(name, _scenario),
    do: ["#{name}: carries no shape, turn counts or stages"]

  defp turn_problems(name, _dispatched, 0), do: ["#{name}: no turn was processed"]

  defp turn_problems(name, dispatched, processed) when dispatched != processed,
    do: ["#{name}: #{processed} of #{dispatched} dispatched turns were processed"]

  defp turn_problems(_name, _dispatched, _processed), do: []

  defp shape_problems(name, shape, stages, processed) do
    shape
    |> Enum.sort()
    |> Enum.flat_map(fn {stage, per_turn} ->
      count_problem(name, stage, per_turn * processed, Map.get(stages, stage))
    end)
  end

  defp count_problem(name, stage, expected, nil),
    do: ["#{name}/#{stage}: missing; its turns record #{expected} samples"]

  defp count_problem(name, stage, expected, %{"count" => expected} = stats),
    do: stats_problems(name, stage, stats)

  defp count_problem(name, stage, expected, %{"count" => count}),
    do: ["#{name}/#{stage}: #{count} samples; its turns record #{expected}"]

  defp stats_problems(_name, _stage, %{"p50_us" => p50, "p95_us" => p95, "resolution_us" => res})
       when is_integer(p50) and is_integer(p95) and is_integer(res) and res > 0,
       do: []

  defp stats_problems(name, stage, _stats),
    do: ["#{name}/#{stage}: its statistics carry no p50, p95 or source resolution"]

  defp unexpected_stages(name, shape, stages) do
    stages
    |> Enum.reject(fn {stage, _stats} -> Map.has_key?(shape, stage) end)
    |> Enum.sort()
    |> Enum.map(fn {stage, stats} ->
      "#{name}/#{stage}: #{stats["count"]} samples of a stage outside the scenario's shape"
    end)
  end

  @doc """
  Median-merge the passes of one run (`--runs N`), given in the order they ran.

  Every pass is validated first, and every pass must hold the same scenarios
  with the same shapes and turn counts: a pass that lost a stage or a scenario
  is refused, never merged around. Each statistic becomes the median of that
  field across the passes (`resolution_us` the coarsest), as do a scenario's
  wall time and throughput; the first pass supplies the rest (git sha,
  timestamp, configuration), and `config.runs` the count.
  """
  @spec aggregate([map()]) :: {:ok, map()} | {:error, [String.t()]}
  def aggregate([first | _rest] = passes) do
    with :ok <- validate_passes(passes),
         :ok <- same_shape(passes) do
      {:ok, merge(first, passes)}
    end
  end

  defp validate_passes(passes) do
    passes
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {pass, index} -> pass_problems(pass, index) end)
    |> verdict()
  end

  defp pass_problems(pass, index) do
    case validate(pass) do
      :ok -> []
      {:error, problems} -> Enum.map(problems, &"pass #{index}: #{&1}")
    end
  end

  defp same_shape([first | rest]) do
    expected = shape_signature(first)

    rest
    |> Enum.with_index(2)
    |> Enum.reject(fn {pass, _index} -> shape_signature(pass) == expected end)
    |> Enum.map(fn {_pass, index} ->
      "pass #{index}: holds other scenarios, shapes or turn counts than pass 1"
    end)
    |> verdict()
  end

  defp shape_signature(%{"scenarios" => scenarios}) do
    Map.new(scenarios, fn {name, scenario} ->
      {name, {scenario["shape"], scenario["messages_dispatched"], Map.keys(scenario["stages"])}}
    end)
  end

  defp merge(first, passes) do
    scenarios =
      Map.new(first["scenarios"], fn {name, scenario} ->
        {name, merge_scenario(scenario, Enum.map(passes, &get_in(&1, ["scenarios", name])))}
      end)

    first
    |> Map.put("scenarios", scenarios)
    |> Map.update("config", %{"runs" => length(passes)}, &Map.put(&1, "runs", length(passes)))
  end

  defp merge_scenario(scenario, runs) do
    stages =
      Map.new(scenario["stages"], fn {stage, stats} ->
        {stage, merge_stats(stats, Enum.map(runs, &get_in(&1, ["stages", stage])))}
      end)

    scenario
    |> Map.put("stages", stages)
    |> Map.put("wall_time_us", median(Enum.map(runs, & &1["wall_time_us"])))
    |> Map.put(
      "throughput_messages_per_second",
      median(Enum.map(runs, & &1["throughput_messages_per_second"]))
    )
  end

  defp merge_stats(template, stats_list) do
    Map.new(template, fn {key, _value} ->
      values = Enum.map(stats_list, &Map.fetch!(&1, key))
      {key, merge_field(key, values)}
    end)
  end

  defp merge_field("resolution_us", values), do: Enum.max(values)
  defp merge_field(_key, values), do: median(values)

  defp median(values) do
    sorted = Enum.sort(values)
    count = length(sorted)
    mid = div(count, 2)

    if rem(count, 2) == 1 do
      Enum.at(sorted, mid)
    else
      middle_mean(Enum.at(sorted, mid - 1), Enum.at(sorted, mid))
    end
  end

  defp middle_mean(low, high) when is_integer(low) and is_integer(high), do: div(low + high, 2)
  defp middle_mean(low, high), do: (low + high) / 2

  @spec compare_files(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def compare_files(old_path, new_path, opts \\ []) do
    with {:ok, old} <- read_json(old_path),
         {:ok, new} <- read_json(new_path) do
      {:ok, compare(old, new, opts)}
    end
  end

  @doc """
  Judges `new` (the candidate) against `old` (the baseline), both as their
  JSON files hold them. See the moduledoc for the statuses.
  """
  @spec compare(map(), map(), keyword()) :: map()
  def compare(old, new, opts \\ []) when is_map(old) and is_map(new) do
    case comparable(old, new) do
      :ok -> judge(old, new, thresholds(opts))
      {:error, problems} -> invalid_comparison(problems)
    end
  end

  defp comparable(old, new) do
    problems =
      report_problems("baseline", old) ++
        report_problems("candidate", new) ++ lost_scenarios(old, new)

    verdict(problems)
  end

  defp report_problems(role, report) do
    case validate(report) do
      :ok -> []
      {:error, problems} -> Enum.map(problems, &"#{role}: #{&1}")
    end
  end

  defp lost_scenarios(%{"scenarios" => old}, %{"scenarios" => new})
       when is_map(old) and is_map(new) do
    old
    |> Map.keys()
    |> Enum.reject(&Map.has_key?(new, &1))
    |> Enum.sort()
    |> Enum.map(&"#{&1}: in the baseline and missing from the candidate")
  end

  defp lost_scenarios(_old, _new), do: []

  defp invalid_comparison(problems) do
    %{
      status: :invalid,
      problems: problems,
      summary: summary([]),
      rows: [],
      regressions: [],
      warnings: [],
      missing: [],
      unresolved: []
    }
  end

  defp judge(old, new, thresholds) do
    rows = comparison_rows(old, new, thresholds)

    %{
      status: comparison_status(rows),
      problems: [],
      summary: summary(rows),
      rows: rows,
      regressions: Enum.filter(rows, &(&1.status in [:fail, :missing])),
      warnings: Enum.filter(rows, &(&1.status == :warn)),
      missing: Enum.filter(rows, &(&1.status == :missing)),
      unresolved: Enum.filter(rows, &(&1.status == :unresolved))
    }
  end

  defp thresholds(opts) do
    %{
      warn_ratio: Keyword.get(opts, :warn_ratio, @default_warn_ratio),
      fail_ratio: Keyword.get(opts, :fail_ratio, @default_fail_ratio),
      min_significant_us: Keyword.get(opts, :min_significant_us, @default_min_significant_us),
      min_delta_us: Keyword.get(opts, :min_delta_us, @default_min_delta_us)
    }
  end

  defp read_json(path) do
    with {:ok, contents} <- File.read(path),
         {:ok, decoded} <- Jason.decode(contents) do
      {:ok, decoded}
    end
  end

  # Every stage of every scenario either report holds: one of the baseline the
  # candidate lost is a `:missing` row, one only the candidate has a `:new` row.
  defp comparison_rows(old, new, thresholds) do
    new["scenarios"]
    |> Enum.sort()
    |> Enum.flat_map(fn {scenario, new_scenario} ->
      old_stages = get_in(old, ["scenarios", scenario, "stages"]) || %{}

      scenario_rows(
        {scenario, new_scenario["shape"]},
        old_stages,
        new_scenario["stages"],
        thresholds
      )
    end)
  end

  defp scenario_rows({scenario, shape}, old_stages, new_stages, thresholds) do
    (Map.keys(old_stages) ++ Map.keys(new_stages))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(fn stage ->
      judged = {scenario, Map.get(shape, stage)}
      build_row(judged, stage, old_stages[stage], new_stages[stage], thresholds)
    end)
  end

  defp build_row({scenario, _per_turn}, stage, old_stats, nil, _thresholds) do
    row(
      scenario,
      stage,
      old_stats,
      nil,
      :missing,
      "in the baseline and missing from the candidate"
    )
  end

  defp build_row({scenario, _per_turn}, stage, nil, new_stats, _thresholds) do
    row(scenario, stage, nil, new_stats, :new, "not in the baseline")
  end

  defp build_row({scenario, _per_turn} = judged, stage, old_stats, new_stats, thresholds) do
    {status, note} = stage_status(judged, old_stats, new_stats, thresholds)
    row(scenario, stage, old_stats, new_stats, status, note)
  end

  defp row(scenario, stage, old_stats, new_stats, status, note) do
    %{
      scenario: scenario,
      stage: stage,
      old_p50_us: stat(old_stats, "p50_us"),
      new_p50_us: stat(new_stats, "p50_us"),
      # p95 is reported for visibility but never gated on (too noisy).
      old_p95_us: stat(old_stats, "p95_us"),
      new_p95_us: stat(new_stats, "p95_us"),
      delta_ratio: delta_ratio(stat(old_stats, "p50_us"), stat(new_stats, "p50_us")),
      status: status,
      note: note
    }
  end

  defp stat(nil, _key), do: nil
  defp stat(stats, key), do: Map.fetch!(stats, key)

  defp delta_ratio(old, new) when is_number(old) and is_number(new),
    do: Float.round(ratio(old, new), 4)

  defp delta_ratio(_old, _new), do: nil

  defp ratio(0, new), do: if(new > 0, do: 1.0, else: 0.0)
  defp ratio(old, new), do: (new - old) / old

  defp stage_status({scenario, _per_turn}, _old_stats, _new_stats, _thresholds)
       when scenario in @informational_scenarios,
       do: {:info, "informational scenario, never gated"}

  defp stage_status({_scenario, per_turn}, _old_stats, _new_stats, _thresholds)
       when is_integer(per_turn) and per_turn > 1,
       do: {:info, "#{per_turn} per turn, so not one operation: never gated"}

  defp stage_status(_judged, old_stats, new_stats, t) do
    old_us = old_stats["p50_us"]
    new_us = new_stats["p50_us"]
    floor = Enum.max([t.min_delta_us, old_stats["resolution_us"], new_stats["resolution_us"]])
    ratio = ratio(old_us, new_us)

    cond do
      not resolvable?(old_us, floor, t) -> unresolvable_status(old_us, new_us, ratio, floor, t)
      abs(new_us - old_us) < floor -> {:ok, nil}
      ratio > t.fail_ratio -> {:fail, nil}
      ratio > t.warn_ratio -> {:warn, nil}
      true -> {:ok, nil}
    end
  end

  # From a baseline too fast to resolve, a regression still fails once it grew
  # past the fail ratio and by twice the floor, so it is no flip of a quantized
  # source between two adjacent readings: one large enough to see is never
  # hidden as unresolved.
  defp unresolvable_status(old_us, new_us, ratio, floor, t) do
    if new_us - old_us >= 2 * floor and new_us >= t.min_significant_us and ratio > t.fail_ratio,
      do: {:fail, "grew by twice the #{floor} µs floor from a baseline too fast to resolve"},
      else: {:unresolved, unresolved_note(old_us, floor, t)}
  end

  defp resolvable?(old_us, floor, t) do
    old_us >= t.min_significant_us and old_us * t.fail_ratio >= floor
  end

  defp unresolved_note(old_us, floor, t) do
    "baseline p50 #{old_us} µs: a #{round(t.fail_ratio * 100)}% move stays under the " <>
      "#{floor} µs floor (noise #{t.min_delta_us} µs, source resolution) or under " <>
      "#{t.min_significant_us} µs"
  end

  # Judged rows are the ones with a verdict: `:missing` is a failed one.
  @judged [:ok, :warn, :fail, :missing]

  defp comparison_status(rows) do
    statuses = MapSet.new(rows, & &1.status)

    cond do
      MapSet.member?(statuses, :fail) or MapSet.member?(statuses, :missing) -> :fail
      MapSet.member?(statuses, :warn) -> :warn
      not Enum.any?(rows, &(&1.status in @judged)) -> :unresolved
      true -> :ok
    end
  end

  defp summary(rows) do
    %{
      measurements: length(rows),
      judged: Enum.count(rows, &(&1.status in @judged)),
      regressions: Enum.count(rows, &(&1.status == :fail)),
      missing: Enum.count(rows, &(&1.status == :missing)),
      warnings: Enum.count(rows, &(&1.status == :warn)),
      unresolved: Enum.count(rows, &(&1.status == :unresolved)),
      informational: Enum.count(rows, &(&1.status == :info)),
      new: Enum.count(rows, &(&1.status == :new))
    }
  end
end
