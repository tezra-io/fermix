defmodule FermixTestSupport.DeclaredStores do
  @moduledoc """
  Every store the code declares: each `fermix_core` module that declares its
  migrations and the floor each adds (`migration_floors/0`, `StoreFloor`), as
  `Memory.Repo`, `Harness.MachineStore.Sql` and `ComputerHistory.Spool` do.

  `rollback_target_test.exs` holds the rollback claim to every one of them,
  and `store_openers_test.exs` holds every store an opener checks to one of
  them, so a new store with floors is held to the claim without being named
  there.
  """

  @doc "The modules, sorted."
  @spec modules() :: [module()]
  def modules do
    {:ok, modules} = :application.get_key(:fermix_core, :modules)
    :ok = :code.ensure_modules_loaded(modules)
    modules |> Enum.filter(&function_exported?(&1, :migration_floors, 0)) |> Enum.sort()
  end
end
