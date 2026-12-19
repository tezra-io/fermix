defmodule FermixCore.Release.RollbackTargetTest do
  @moduledoc """
  `scripts/release/rollback_target.json` names the candidate's rollback target,
  or says that no older release reads the candidate's data, which skips the
  rollback rehearsal (docs/RELEASING.md, Rollback). Each such claim is held to
  the code that declares what it claims:

  - `first_floor_aware: true` only while nothing in the candidate needs a
    newer reader than an engine from before floors: settings generation 1 and
    no floor declared by any migration of any store the code declares
    (`FermixTestSupport.DeclaredStores`, so a new store is held here unnamed);
  - `raises_memory_floor` only for the release it names, which must be this
    build's own version, and only naming a floor a `memory.db` migration
    declares: an older engine cannot start on a `memory.db` holding a floor it
    lacks, so that release is its own rollback floor. A later release that
    raises nothing carries another version, and fails here until it names its
    target.

  The release job runs this file whenever the target file names no target.
  """
  use ExUnit.Case, async: true

  alias FermixCore.BuildInfo
  alias FermixCore.ComputerHistory.Spool
  alias FermixCore.Harness.MachineStore.Sql
  alias FermixCore.Memory.Repo
  alias FermixCore.Setup.SettingsGeneration
  alias FermixCore.StoreFloor
  alias FermixTestSupport.DeclaredStores

  @target Path.expand("../../../../../scripts/release/rollback_target.json", __DIR__)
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

  # A sanity floor: the stores this build has are among those the claim reads.
  test "the claim reads every store the code declares" do
    assert [Repo, Sql, Spool] -- DeclaredStores.modules() == []
  end

  describe "a claim checked against a build" do
    setup do
      %{build: %{version: "0.24.0", generation: 1, memory: [], floors: [{"Lantern", []}]}}
    end

    test "the first floor-aware claim holds only at generation 1 with no floor declared", ctx do
      first = %{"first_floor_aware" => true, "raises_memory_floor" => nil}

      assert untrue(first, ctx.build) == []

      assert untrue(first, %{ctx.build | generation: 2, floors: [{"Lantern", [2]}]}) ==
               ["the settings generation is 2", "Lantern declares floor(s) [2]"]
    end

    test "a raised memory.db floor holds only for this build's version and a declared floor",
         ctx do
      build = %{ctx.build | memory: [90], floors: [{"Repo", [90]}, {"Lantern", [2]}]}
      own = &%{"first_floor_aware" => false, "raises_memory_floor" => &1}

      assert untrue(own.(%{"version" => "0.24.0", "floor" => 90}), build) == []

      assert untrue(own.(%{"version" => "0.23.0", "floor" => 90}), build) ==
               ["it names release 0.23.0, and this build is 0.24.0"]

      assert untrue(own.(%{"version" => "0.24.0", "floor" => 2}), build) ==
               ["memory.db declares floor(s) [90], not 2"]
    end

    test "a file that names a target claims nothing the code must hold", ctx do
      named = %{"first_floor_aware" => false, "raises_memory_floor" => nil, "tag" => "v0.23.0"}
      assert untrue(named, %{ctx.build | generation: 2}) == []
    end
  end

  # The floors of memory.db, the home, which a release raising one names, and
  # of every store the code declares, by the module that declares them.
  defp build do
    %{
      version: BuildInfo.product_version(),
      generation: SettingsGeneration.generation(),
      memory: StoreFloor.required(Repo.migration_floors()),
      floors:
        for(
          store <- DeclaredStores.modules(),
          do: {inspect(store), StoreFloor.required(store.migration_floors())}
        )
    }
  end

  # Each way the claim the file makes is untrue of `build`.
  defp untrue(%{"first_floor_aware" => true}, build) do
    generation =
      if build.generation == 1, do: [], else: ["the settings generation is #{build.generation}"]

    generation ++
      for {store, [_ | _] = floors} <- build.floors,
          do: "#{store} declares floor(s) #{inspect(floors, charlists: :as_lists)}"
  end

  defp untrue(%{"raises_memory_floor" => %{"version" => version, "floor" => floor}}, build) do
    declared = build.memory

    Enum.reject(
      [
        if(version != build.version,
          do: "it names release #{version}, and this build is #{build.version}"
        ),
        if(floor not in declared,
          do:
            "memory.db declares floor(s) #{inspect(declared, charlists: :as_lists)}, not #{floor}"
        )
      ],
      &is_nil/1
    )
  end

  defp untrue(_names_a_target, _build), do: []

  defp claimed(%{"first_floor_aware" => true}),
    do: "this candidate is the first floor-aware release"

  defp claimed(%{"raises_memory_floor" => %{} = raised}),
    do: "this candidate, #{raised["version"]}, raises memory.db floor #{raised["floor"]}"

  defp claimed(_names_a_target), do: "it names a target"
end
