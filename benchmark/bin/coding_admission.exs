# Whether this eval home's engine would admit a coding run now, asked of the engine.
#
#   FERMIX_HOME=<eval home> mix run --no-start --no-compile benchmark/bin/coding_admission.exs
#
# Calls `FermixCore.Harness.Artifacts.admission_check/1`, the gate `Harness.Manager`
# puts every coding launch through before it spawns anything (M116 §05). The
# daemon's Manager calls it with no option, so its runs root is
# `<FERMIX_HOME>/harness/runs` and its limits are `Harness.Config`'s, read from the
# application environment the boot hydrated from this home's config.toml and
# machine.toml (`config/runtime.exs`, `ConfigStore.bootstrap_runtime_config/1`).
# `mix run` evaluates that same file the same way before this script runs, so this
# VM holds the same environment. The one option given here is `supervised: false`:
# with `--no-start` there is no `CommandHost` to spawn `df` under, and that is the
# engine's own one-shot path, the one `fermix doctor` takes for the same call. It
# changes how `df` is spawned, not what is decided.
#
# Prints one JSON line last: `admitted`, the engine's `kind` when it refuses
# (`quota_exceeded`, `below_min_free`, `free_space_unknown`, its atom as a string),
# the runs root it checked, the limits it decided on (`quota_gb`, `min_free_gb`, as
# `Harness.Config` gives them) and, when it refuses, the engine's own numbers for the
# refusal (`detail`). Writes nothing: a run root that does not exist yet (every
# trial starts from a snapshot without `harness/`) is what the engine sees too.
# Any other answer from the engine raises, so a caller never reads a guess.

defmodule CodingAdmission do
  alias FermixCore.Harness.Artifacts
  alias FermixCore.Harness.Config
  alias FermixCore.Setup.ConfigStore

  def main([]) do
    home = eval_home!()
    root = Artifacts.runs_root()
    same_root!(home, root)
    limits = %{quota_gb: Config.artifact_quota_gb(), min_free_gb: Config.min_free_gb()}

    Artifacts.admission_check(supervised: false)
    |> answer(root, limits)
    |> Jason.encode!()
    |> IO.puts()
  end

  def main(_args) do
    raise ArgumentError, "usage: coding_admission.exs (FERMIX_HOME set to an eval home)"
  end

  defp answer(:ok, root, limits),
    do: Map.merge(limits, %{admitted: true, kind: nil, runs_root: root, detail: %{}})

  defp answer({:error, {:artifact_quota, %{kind: kind} = detail}}, root, limits)
       when is_atom(kind) do
    Map.merge(limits, %{
      admitted: false,
      kind: Atom.to_string(kind),
      runs_root: root,
      detail: detail |> Map.delete(:kind) |> Map.new(fn {key, value} -> {key, json(value)} end)
    })
  end

  defp answer(other, _root, _limits),
    do: raise("admission_check gave an answer this helper does not know: #{inspect(other)}")

  # The engine's numbers stay numbers; a reason (`free_space_unknown`) is a term, kept
  # as the engine would print it.
  defp json(value) when is_integer(value), do: value
  defp json(value), do: inspect(value)

  defp eval_home! do
    home = System.fetch_env!("FERMIX_HOME") |> Path.expand()
    leaf = home |> Path.basename() |> String.downcase()

    unless String.contains?(leaf, "eval") or String.contains?(leaf, "e2e") do
      raise "refusing to probe coding admission outside a disposable eval home: #{home}"
    end

    home
  end

  # The root the engine resolves is the one under the home this run names: an
  # inherited or relative FERMIX_HOME would probe some other folder's store.
  defp same_root!(home, root) do
    wanted = Path.join(home, "harness/runs")

    unless Path.expand(root) == wanted and Path.expand(ConfigStore.fermix_home()) == home do
      raise "the engine would check #{root}, not the eval home's #{wanted}"
    end
  end
end

CodingAdmission.main(System.argv())
