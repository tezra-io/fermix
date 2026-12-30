defmodule FermixCore.Release.RollbackTargetTest do
  @moduledoc """
  `scripts/release/rollback_target.json` names the candidate's rollback target,
  or says that no older release reads the candidate's data, which skips the
  rollback rehearsal (docs/RELEASING.md, Rollback). Each such claim is held to
  the code that declares what it claims:

  - `first_floor_aware` only for the release it names, which must be this
    build's own version, and only while the changelog names no other release after
    0.22.1, the last that checks no floor and no settings generation. The next one
    fails here until it names its target;
  - `raises_memory_floor` the same, and only naming a floor a `memory.db`
    migration declares: an older engine cannot start on a `memory.db` holding a
    floor it lacks, so that release is its own rollback floor.

  The release job runs this file whenever the target file names no target.
  """
  use ExUnit.Case, async: true

  alias FermixCore.BuildInfo
  alias FermixCore.Memory.Repo
  alias FermixCore.StoreFloor

  @target Path.expand("../../../../../scripts/release/rollback_target.json", __DIR__)
  @changelog Path.expand("../../../../../CHANGELOG.md", __DIR__)
  @last_before_floors "0.22.1"
  @fields ["commit", "first_floor_aware", "raises_memory_floor", "tag"]

  test "a release says no older release reads its data only while the code says so" do
    claim = @target |> File.read!() |> Jason.decode!()

    assert claim |> Map.keys() |> Enum.sort() == @fields
    untrue = untrue(claim, build())

    assert untrue == [],
           "rollback_target.json says #{claimed(claim)}, but #{Enum.join(untrue, " and ")}. " <>
             "Name the oldest release its data can go back to instead (docs/RELEASING.md, " <>
             "Rollback)."
  end

  # A sanity floor: the changelog is read as it is written.
  test "the changelog names the last release that checks no floor" do
    assert @last_before_floors in released(File.read!(@changelog))
  end

  describe "a claim checked against a build" do
    setup do
      %{build: %{version: "0.24.0", memory: [], released: ["0.24.0", "0.22.1", "0.9.0"]}}
    end

    test "the first floor-aware claim holds only for this build's version", ctx do
      first = &%{"first_floor_aware" => &1, "raises_memory_floor" => nil}

      assert untrue(first.("0.24.0"), ctx.build) == []

      assert untrue(first.("0.23.0"), ctx.build) ==
               ["it names release 0.23.0, and this build is 0.24.0"]
    end

    test "nor for a release after the first one that checks floors", ctx do
      first = %{"first_floor_aware" => "0.24.0", "raises_memory_floor" => nil}
      build = %{ctx.build | released: ["0.24.0", "0.23.0", "0.22.1"]}

      assert untrue(first, build) ==
               ["release 0.23.0 came after 0.22.1, the last that checks no floor"]
    end

    test "a raised memory.db floor holds only for this build's version and a declared floor",
         ctx do
      build = %{ctx.build | memory: [90]}
      own = &%{"first_floor_aware" => nil, "raises_memory_floor" => &1}

      assert untrue(own.(%{"version" => "0.24.0", "floor" => 90}), build) == []

      assert untrue(own.(%{"version" => "0.23.0", "floor" => 90}), build) ==
               ["it names release 0.23.0, and this build is 0.24.0"]

      assert untrue(own.(%{"version" => "0.24.0", "floor" => 2}), build) ==
               ["memory.db declares floor(s) [90], not 2"]
    end

    test "a file that names a target claims nothing the code must hold", ctx do
      named = %{"first_floor_aware" => nil, "raises_memory_floor" => nil, "tag" => "v0.23.0"}
      assert untrue(named, ctx.build) == []
    end
  end

  # The floors of memory.db, the home, which a release raising one names.
  defp build do
    %{
      version: BuildInfo.product_version(),
      memory: StoreFloor.required(Repo.migration_floors()),
      released: released(File.read!(@changelog))
    }
  end

  # Every release the changelog has an entry of, the one being cut included.
  defp released(changelog),
    do:
      ~r/^## \[(\d+\.\d+\.\d+)\]/m
      |> Regex.scan(changelog, capture: :all_but_first)
      |> List.flatten()

  # Each way the claim the file makes is untrue of `build`.
  defp untrue(%{"first_floor_aware" => version}, build) when is_binary(version) do
    earlier =
      for other <- build.released,
          other != version and Version.compare(other, @last_before_floors) == :gt,
          do: "release #{other} came after #{@last_before_floors}, the last that checks no floor"

    another_version(version, build) ++ if(version == build.version, do: earlier, else: [])
  end

  defp untrue(%{"raises_memory_floor" => %{"version" => version, "floor" => floor}}, build) do
    declared = build.memory

    undeclared =
      if floor in declared,
        do: [],
        else: [
          "memory.db declares floor(s) #{inspect(declared, charlists: :as_lists)}, not #{floor}"
        ]

    another_version(version, build) ++ undeclared
  end

  defp untrue(_names_a_target, _build), do: []

  defp another_version(version, %{version: version}), do: []

  defp another_version(version, build),
    do: ["it names release #{version}, and this build is #{build.version}"]

  defp claimed(%{"first_floor_aware" => version}) when is_binary(version),
    do: "this candidate, #{version}, is the first floor-aware release"

  defp claimed(%{"raises_memory_floor" => %{} = raised}),
    do: "this candidate, #{raised["version"]}, raises memory.db floor #{raised["floor"]}"

  defp claimed(_names_a_target), do: "it names a target"
end
