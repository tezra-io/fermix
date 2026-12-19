defmodule FermixCore.Release.RollbackTargetTest do
  @moduledoc """
  `scripts/release/rollback_target.json` may say the candidate is the first
  floor-aware release, which skips the rollback rehearsal, only while nothing
  in the candidate needs a newer reader than an engine from before floors:
  settings generation 1 and no store floor declared by any migration
  (docs/RELEASING.md, First floor-aware release). The floors and the
  generation are read from the code that declares them. The release job runs
  this file whenever the target file makes that claim.
  """
  use ExUnit.Case, async: true

  alias FermixCore.ComputerHistory.Spool
  alias FermixCore.Harness.MachineStore.Sql
  alias FermixCore.Memory.Repo
  alias FermixCore.Setup.SettingsGeneration
  alias FermixCore.StoreFloor

  @target Path.expand("../../../../../scripts/release/rollback_target.json", __DIR__)

  test "a release says it is the first floor-aware one only while its data needs no newer reader" do
    claim = @target |> File.read!() |> Jason.decode!()

    assert Map.keys(claim) |> Enum.sort() == ["commit", "first_floor_aware", "tag"]
    assert claim["first_floor_aware"] in [true, false]

    if claim["first_floor_aware"] do
      assert untrue(claim_holders()) == [],
             "rollback_target.json says this candidate is the first floor-aware release, " <>
               "but #{Enum.join(untrue(claim_holders()), " and ")}. Name the oldest release " <>
               "its data can go back to instead (docs/RELEASING.md, Rollback)."
    end
  end

  defp claim_holders do
    [
      {"the settings generation", SettingsGeneration.generation()},
      {"memory.db", StoreFloor.required(Repo.migration_floors())},
      {"coding.db", StoreFloor.required(Sql.migration_floors())},
      {"history.db", StoreFloor.required(Spool.migration_floors())}
    ]
  end

  defp untrue(holders) do
    Enum.flat_map(holders, fn
      {"the settings generation", 1} -> []
      {"the settings generation", generation} -> ["the settings generation is #{generation}"]
      {_store, []} -> []
      {store, floors} -> ["#{store} declares floor(s) #{inspect(floors)}"]
    end)
  end
end
