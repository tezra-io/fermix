defmodule FermixCore.Harness.CodingAdmissionHelperTest do
  @moduledoc """
  `benchmark/bin/coding_admission.exs`, the capability runner's coding admission probe
  (M116 §05), run for real the way the runner runs it: `mix run --no-start
  --no-compile` from the checkout, in an eval home of its own, on the build this suite
  runs on. The helper asks `Harness.Artifacts.admission_check/1` what the daemon's
  Manager asks it, so every answer here is the engine's: admitted on a home with no
  runs directory yet (every trial starts from a snapshot without one), and each
  refusal kind, made through the home's own `[fermix_core.harness]` limits or a `df`
  that fails. No disk is filled: the store over its quota is one sparse file.

  Tagged `:subprocess` (`mix test --exclude subprocess` skips it).
  """
  use ExUnit.Case, async: false

  alias FermixCore.Harness.Config

  @checkout Path.expand("../../../../..", __DIR__)
  @helper Path.join(@checkout, "benchmark/bin/coding_admission.exs")
  # Over a 1 GB quota however the engine counts a gigabyte, and sparse: no disk used.
  @store_bytes 2_147_483_648

  @moduletag :tmp_dir
  @moduletag :subprocess
  # A child `mix` boots inside each test. With every core busy that boot alone
  # takes about a minute, so the default 60 s would fail a run that is only
  # slow; this is the bound on a child that hangs.
  @moduletag timeout: 300_000

  test "a home with no runs directory yet is admitted under the engine's own limits", %{
    tmp_dir: tmp
  } do
    home = eval_home(tmp, nil)

    assert %{"admitted" => true, "kind" => nil, "detail" => %{}} = answer = probe!(home)
    # The line's keys, as the runner reads them (`run_capability.py`, `_ADMISSION_KEYS`).
    assert answer |> Map.keys() |> Enum.sort() ==
             ~w(admitted detail kind min_free_gb quota_gb runs_root)

    assert answer["runs_root"] == Path.join(home, "harness/runs")
    assert answer["quota_gb"] == Config.artifact_quota_gb([])
    assert answer["min_free_gb"] == Config.min_free_gb([])
    refute File.exists?(Path.join(home, "harness"))
  end

  test "the limits are the ones the home's config.toml sets", %{tmp_dir: tmp} do
    home = eval_home(tmp, "artifact_quota_gb = 7\nmin_free_gb = 1\n")

    assert %{"admitted" => true, "quota_gb" => 7, "min_free_gb" => 1} = probe!(home)
  end

  test "a store over the home's quota is refused as quota_exceeded", %{tmp_dir: tmp} do
    home = eval_home(tmp, "artifact_quota_gb = 1\n")
    run = Path.join(home, "harness/runs/hr_4e1b9c07d2a35f68")
    File.mkdir_p!(run)
    sparse!(Path.join(run, "events.jsonl"), @store_bytes)

    assert %{"admitted" => false, "kind" => "quota_exceeded", "quota_gb" => 1} =
             answer = probe!(home)

    assert answer["detail"]["used_bytes"] == @store_bytes
    assert answer["detail"]["quota_bytes"] in 1..@store_bytes
  end

  test "free space below the home's floor is refused as below_min_free", %{tmp_dir: tmp} do
    # A floor of a pebibyte, which no disk this runs on has free.
    home = eval_home(tmp, "min_free_gb = 1048576\n")

    assert %{"admitted" => false, "kind" => "below_min_free"} = answer = probe!(home)
    assert answer["detail"]["free_bytes"] < answer["detail"]["min_free_bytes"]
  end

  test "free space the engine cannot read is refused as free_space_unknown", %{tmp_dir: tmp} do
    home = eval_home(tmp, nil)
    bin = Path.join(tmp, "bin")
    File.mkdir_p!(bin)
    df = Path.join(bin, "df")
    File.write!(df, "#!/bin/sh\nexit 1\n")
    File.chmod!(df, 0o755)

    assert %{"admitted" => false, "kind" => "free_space_unknown"} =
             answer = probe!(home, [{"PATH", bin <> ":" <> System.fetch_env!("PATH")}])

    assert answer["detail"]["reason"] == "{:df_failed, 1}"
  end

  test "a home that is no eval home is refused before anything is asked", %{tmp_dir: tmp} do
    home = Path.join(tmp, "plain-home")
    File.mkdir_p!(home)

    {out, status} = run(home, [])
    assert status != 0
    assert out =~ "refusing to probe coding admission outside a disposable eval home"
  end

  defp eval_home(tmp, harness_table) do
    home = Path.join(tmp, "coding-eval")
    File.mkdir_p!(home)

    if harness_table,
      do: File.write!(Path.join(home, "config.toml"), "[fermix_core.harness]\n" <> harness_table)

    home
  end

  defp sparse!(path, bytes) do
    {:ok, file} = :file.open(String.to_charlist(path), [:write, :raw])

    try do
      {:ok, ^bytes} = :file.position(file, bytes)
      :ok = :file.truncate(file)
    after
      :ok = :file.close(file)
    end
  end

  defp probe!(home, env \\ []) do
    {out, status} = run(home, env)
    assert status == 0, "coding_admission.exs exited #{status}:\n#{out}"
    out |> String.split("\n", trim: true) |> List.last() |> Jason.decode!()
  end

  defp run(home, env) do
    System.cmd("mix", ["run", "--no-start", "--no-compile", @helper],
      cd: @checkout,
      env: [{"FERMIX_HOME", home}, {"MIX_ENV", Atom.to_string(Mix.env())} | env],
      stderr_to_stdout: true
    )
  end
end
