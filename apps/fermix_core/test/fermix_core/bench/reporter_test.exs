defmodule FermixCore.Bench.ReporterTest do
  use ExUnit.Case, async: true

  alias FermixCore.Bench.Reporter

  test "writes JSON reports and gates regressions on the p50 median" do
    dir = FermixTestSupport.SafeRm.make_tmp_dir!("bench-reporter")
    old_path = Path.join(dir, "old.json")
    new_path = Path.join(dir, "new.json")

    # Both stages are well above the absolute floors so the ratio gate applies:
    # provider_call +80% -> fail, prompt_context +30% -> warn.
    old = report(provider_p50: 100, prompt_p50: 100)
    new = report(provider_p50: 180, prompt_p50: 130)

    try do
      assert :ok = Reporter.write_json(old, old_path)
      assert :ok = Reporter.write_json(new, new_path)

      assert {:ok, diff} =
               Reporter.compare_files(old_path, new_path, warn_ratio: 0.2, fail_ratio: 0.5)

      assert diff.status == :fail
      assert %{measurements: 3, regressions: 1, warnings: 1, judged: 3} = diff.summary
      assert [%{scenario: "shared_text_minimal", stage: "provider_call"} = row] = diff.regressions
      assert row.delta_ratio == 0.8
      assert [%{stage: "prompt_context", status: :warn}] = diff.warnings
    after
      FermixTestSupport.SafeRm.rm_rf!(dir)
    end
  end

  test "p95 jitter alone never trips the gate (gate is p50, not p95)" do
    # p50 identical, p95 doubled — the old p95 gate would fail; the p50 gate is :ok.
    old = report(provider_p50: 50, prompt_p50: 50, provider_p95: 60, prompt_p95: 60)
    new = report(provider_p50: 50, prompt_p50: 50, provider_p95: 200, prompt_p95: 200)

    diff = Reporter.compare(old, new)

    assert diff.status == :ok
    assert diff.summary.regressions == 0
    assert diff.summary.warnings == 0
  end

  # A stage the gate cannot resolve never passes: a 1 µs -> 2 µs swing is
  # +100% and a 7 -> 11 µs move +57%, both under the floors the gate needs to
  # tell a regression from jitter. A comparison of nothing else judged nothing.
  test "a stage too fast for the gate to resolve is reported unresolved, never ok" do
    old = report(provider_p50: 1, prompt_p50: 7, message_p50: 8)
    new = report(provider_p50: 2, prompt_p50: 11, message_p50: 8)

    diff = Reporter.compare(old, new)

    assert diff.status == :unresolved
    assert Enum.map(diff.rows, & &1.status) == [:unresolved, :unresolved, :unresolved]
    assert diff.summary.unresolved == 3
    assert hd(diff.rows).note =~ "baseline p50 8 µs"
  end

  # A stage whose source reports whole milliseconds reads 0 or 1000 µs.
  test "a stage read to the millisecond is unresolved until its median clears two milliseconds" do
    ms_stats = fn p50 -> stats(p50, p50, resolution_us: 1_000) end

    old = put_stage(report(provider_p50: 100, prompt_p50: 100), "provider_call", ms_stats.(0))
    new = put_stage(report(provider_p50: 100, prompt_p50: 100), "provider_call", ms_stats.(1_000))
    assert %{status: :unresolved} = row(Reporter.compare(old, new), "provider_call")

    old = put_stage(old, "provider_call", ms_stats.(4_000))
    new = put_stage(new, "provider_call", ms_stats.(4_000))
    assert %{status: :ok} = row(Reporter.compare(old, new), "provider_call")
  end

  test "a regression past every floor fails even from a baseline too fast to resolve" do
    old = report(provider_p50: 5, prompt_p50: 100)
    new = report(provider_p50: 500, prompt_p50: 100)

    diff = Reporter.compare(old, new)

    assert diff.status == :fail
    assert [%{stage: "provider_call", status: :fail}] = diff.regressions
  end

  test "a real regression above the floors still fails" do
    old = report(provider_p50: 40, prompt_p50: 40)
    new = report(provider_p50: 90, prompt_p50: 40)

    diff = Reporter.compare(old, new)

    assert diff.status == :fail
    assert [%{stage: "provider_call", delta_ratio: 1.25}] = diff.regressions
  end

  test "informational (contention) scenarios never flip the gate" do
    contention = fn p50 -> scenario(%{"agent_mailbox" => stats(p50, p50)}) end

    old =
      put_scenario(
        report(provider_p50: 100, prompt_p50: 100),
        "shared_fifo_contention",
        contention.(100)
      )

    # A 10x "regression" on a contention scenario must still gate :ok (:info row).
    new =
      put_scenario(
        report(provider_p50: 100, prompt_p50: 100),
        "shared_fifo_contention",
        contention.(1000)
      )

    diff = Reporter.compare(old, new)

    assert diff.status == :ok
    assert %{regressions: 0, warnings: 0} = diff.summary
    assert %{scenario: "shared_fifo_contention", status: :info} = row(diff, "agent_mailbox")
  end

  # The durable scenarios sync each chat row to disk, so a capture follows the
  # disk: same-code captures read `receipt_to_rows` at 2,270 µs and then 5,416,
  # each the median of five passes.
  test "the durable scenarios follow the disk, so they never flip the gate" do
    durable = fn p50 -> scenario(%{"receipt_to_rows" => stats(p50, p50)}) end

    for name <- ["durable_text_minimal", "durable_text_with_tools"] do
      old = put_scenario(report(provider_p50: 100, prompt_p50: 100), name, durable.(2270))
      new = put_scenario(report(provider_p50: 100, prompt_p50: 100), name, durable.(5416))

      diff = Reporter.compare(old, new)

      assert {name, diff.status} == {name, :ok}
      assert %{scenario: ^name, status: :info} = row(diff, "receipt_to_rows")
    end
  end

  # A stage a turn records twice pools two operations; its median is neither's.
  test "a stage a turn records more than once is reported and never judged" do
    pooled = fn p50 ->
      scenario(%{"provider_call" => stats(p50, p50, count: 20)})
      |> put_in(["shape", "provider_call"], 2)
    end

    old =
      put_scenario(
        report(provider_p50: 100, prompt_p50: 100),
        "shared_text_max_iter",
        pooled.(100)
      )

    new =
      put_scenario(
        report(provider_p50: 100, prompt_p50: 100),
        "shared_text_max_iter",
        pooled.(400)
      )

    diff = Reporter.compare(old, new)

    assert diff.status == :ok

    assert [%{status: :info, note: note}] =
             Enum.filter(diff.rows, &(&1.scenario == "shared_text_max_iter"))

    assert note =~ "2 per turn"
  end

  # `:ok` says only that every judged row passed, so the summary says what was
  # judged and what was not.
  test "the summary counts the rows judged, unresolved, informational and new" do
    old =
      report(provider_p50: 100, prompt_p50: 3)
      |> put_scenario("shared_fifo_contention", scenario(%{"agent_mailbox" => stats(50, 50)}))

    new =
      report(provider_p50: 100, prompt_p50: 3)
      |> put_scenario("shared_fifo_contention", scenario(%{"agent_mailbox" => stats(50, 50)}))
      |> put_scenario("telegram_e2e_text", scenario(%{"receipt_to_reply" => stats(90, 90)}))

    diff = Reporter.compare(old, new)

    assert diff.status == :ok

    assert %{
             measurements: 5,
             judged: 2,
             regressions: 0,
             missing: 0,
             warnings: 0,
             unresolved: 1,
             informational: 1,
             new: 1
           } = diff.summary
  end

  # Deliberate: informational rows never count toward the verdict, so a
  # comparison of informational scenarios alone judged nothing, and a gate that
  # judged nothing has not passed.
  test "a comparison of informational scenarios alone is unresolved" do
    contention =
      put_scenario(
        doc(%{}),
        "shared_fifo_contention",
        scenario(%{"agent_mailbox" => stats(50, 50)})
      )

    diff = Reporter.compare(contention, contention)

    assert diff.status == :unresolved
    assert %{judged: 0, informational: 1} = diff.summary
  end

  # Red case: a stage the candidate lost must fail the comparison by name, not
  # drop out of it, even when the candidate's own shape no longer has it.
  test "a stage in the baseline and missing from the candidate fails and is named" do
    old = report(provider_p50: 100, prompt_p50: 100)
    new = drop_stage(report(provider_p50: 100, prompt_p50: 100), "prompt_context")
    assert :ok = Reporter.validate(new)

    diff = Reporter.compare(old, new)

    assert diff.status == :fail

    assert [%{scenario: "shared_text_minimal", stage: "prompt_context", status: :missing}] =
             diff.missing

    assert diff.summary.missing == 1
  end

  # Red case: a scenario the candidate lost makes the comparison invalid.
  test "a scenario in the baseline and missing from the candidate makes the comparison invalid" do
    old =
      put_scenario(
        report(provider_p50: 100, prompt_p50: 100),
        "durable_text_minimal",
        scenario(%{"receipt_to_rows" => stats(900, 900)})
      )

    new = report(provider_p50: 100, prompt_p50: 100)

    diff = Reporter.compare(old, new)

    assert diff.status == :invalid

    assert diff.problems == [
             "durable_text_minimal: in the baseline and missing from the candidate"
           ]

    assert diff.rows == []
  end

  test "a required scenario that processed no turn makes the comparison invalid" do
    old = report(provider_p50: 100, prompt_p50: 100)

    new =
      update_in(
        report(provider_p50: 100, prompt_p50: 100),
        ["scenarios", "shared_text_minimal"],
        &zero_turns/1
      )

    diff = Reporter.compare(old, new)

    assert diff.status == :invalid
    assert "candidate: shared_text_minimal: no turn was processed" in diff.problems
  end

  test "validate names a stage missing from the shape's, a wrong count and a stage outside it" do
    scenario =
      scenario(%{"agent_message" => stats(90, 90), "tool_exec" => stats(5, 5)})
      |> put_in(["shape"], %{"agent_message" => 2, "provider_call" => 1})

    assert {:error, problems} = Reporter.validate(doc(%{"shared_text_with_tools" => scenario}))

    assert problems == [
             "shared_text_with_tools/agent_message: 10 samples; its turns record 20",
             "shared_text_with_tools/provider_call: missing; its turns record 10 samples",
             "shared_text_with_tools/tool_exec: 10 samples of a stage outside the scenario's shape"
           ]
  end

  test "a version 1 report is refused by its version" do
    assert {:error, [problem]} = Reporter.validate(%{"version" => 1, "scenarios" => %{}})
    assert problem =~ "version 1"

    assert %{status: :invalid} =
             Reporter.compare(
               %{"version" => 1, "scenarios" => %{}},
               report(provider_p50: 1, prompt_p50: 1)
             )
  end

  test "aggregate/1 median-merges every statistic across the passes, in their order" do
    passes = Enum.map([{10, "a"}, {30, "b"}, {20, "c"}], fn {p50, sha} -> pass(p50, sha) end)

    assert {:ok, merged} = Reporter.aggregate(passes)

    assert get_in(merged, [
             "scenarios",
             "shared_text_minimal",
             "stages",
             "provider_call",
             "p50_us"
           ]) == 20

    assert get_in(merged, ["scenarios", "shared_text_minimal", "wall_time_us"]) == 2_000
    assert merged["git_sha"] == "a"
    assert merged["config"]["runs"] == 3
  end

  # Red case: a later pass that lost a stage must stop the merge, never be
  # merged around (the median of the passes that kept it).
  test "aggregate/1 refuses a pass that lost a stage the first pass recorded" do
    lost =
      pass(30, "b")
      |> update_in(
        ["scenarios", "shared_text_minimal", "stages"],
        &Map.delete(&1, "prompt_context")
      )

    assert {:error, problems} = Reporter.aggregate([pass(10, "a"), lost])

    assert "pass 2: shared_text_minimal/prompt_context: missing; its turns record 10 samples" in problems
  end

  test "aggregate/1 validates a single pass and counts it" do
    assert {:ok, %{"config" => %{"runs" => 1}}} = Reporter.aggregate([pass(10, "a")])
    empty = update_in(pass(10, "a"), ["scenarios", "shared_text_minimal"], &zero_turns/1)

    assert {:error, ["pass 1: shared_text_minimal: no turn was processed" | _]} =
             Reporter.aggregate([empty])
  end

  defp row(diff, stage), do: Enum.find(diff.rows, &(&1.stage == stage))

  defp pass(p50, sha) do
    report(provider_p50: p50, prompt_p50: 100)
    |> Map.put("git_sha", sha)
    |> put_in(["scenarios", "shared_text_minimal", "wall_time_us"], p50 * 100)
  end

  defp report(opts) do
    provider_p50 = Keyword.fetch!(opts, :provider_p50)
    prompt_p50 = Keyword.fetch!(opts, :prompt_p50)
    message_p50 = Keyword.get(opts, :message_p50, 90)
    provider_p95 = Keyword.get(opts, :provider_p95, provider_p50)
    prompt_p95 = Keyword.get(opts, :prompt_p95, prompt_p50)

    doc(%{
      "shared_text_minimal" =>
        scenario(%{
          "agent_message" => stats(message_p50, message_p50),
          "prompt_context" => stats(prompt_p50, prompt_p95),
          "provider_call" => stats(provider_p50, provider_p95)
        })
    })
  end

  defp doc(scenarios),
    do: %{"version" => 2, "git_sha" => "x", "config" => %{}, "scenarios" => scenarios}

  # Ten turns, each recording every stage once.
  defp scenario(stages) do
    %{
      "messages_dispatched" => 10,
      "messages_processed" => 10,
      "wall_time_us" => 1_000,
      "throughput_messages_per_second" => 10_000.0,
      "shape" => Map.new(stages, fn {stage, _stats} -> {stage, 1} end),
      "stages" => stages
    }
  end

  defp zero_turns(scenario) do
    scenario
    |> Map.put("messages_processed", 0)
    |> Map.put("stages", %{})
  end

  defp put_scenario(doc, name, scenario), do: put_in(doc, ["scenarios", name], scenario)

  defp put_stage(doc, stage, stats),
    do: put_in(doc, ["scenarios", "shared_text_minimal", "stages", stage], stats)

  defp drop_stage(doc, stage) do
    doc
    |> update_in(["scenarios", "shared_text_minimal", "stages"], &Map.delete(&1, stage))
    |> update_in(["scenarios", "shared_text_minimal", "shape"], &Map.delete(&1, stage))
  end

  defp stats(p50, p95, opts \\ []) do
    %{
      "count" => Keyword.get(opts, :count, 10),
      "p50_us" => p50,
      "p95_us" => p95,
      "p99_us" => p95,
      "max_us" => p95,
      "mean_us" => p50 * 1.0,
      "stdev_us" => 0.0,
      "resolution_us" => Keyword.get(opts, :resolution_us, 1)
    }
  end
end
